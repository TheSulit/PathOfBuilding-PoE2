-- PoB MCP commands
-- Shared by the headless bridge (bridge.lua) and the live hook inside the PoB app (live.lua).
-- The host object supplies what differs between the two:
--   host.getBuild()            -> the build mode object, or nil when no build is open
--   host.recalc()              recalculate the current build now
--   host.newBuild()            open an empty build
--   host.loadXML(xml, name)    open a build from XML (not linked to a file)
--   host.loadFile(path, name)  open a build file (saving in PoB writes to it)
--   host.checkCanReplace(p)    error if replacing the open build would lose unsaved work
--   host.afterCall()           optional: error message PoB showed instead of throwing
--   host.name                  "headless" or "app"

local json = require("dkjson")

local host
local build -- refreshed from host.getBuild() before every command

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function stripColors(s)
	if type(s) ~= "string" then return s end
	return (s:gsub("%^x%x%x%x%x%x%x", ""):gsub("%^%d", ""))
end

local function recalc()
	host.recalc()
end

local function out()
	return build.calcsTab.mainOutput or { }
end

-- Key stats used for automatic before/after deltas on every change
local KEY_STATS = {
	"CombinedDPS", "TotalDPS", "FullDPS", "AverageHit", "Speed", "CritChance", "HitChance",
	"Life", "EnergyShield", "Mana", "Spirit", "Ward", "Armour", "Evasion",
	"FireResist", "ColdResist", "LightningResist", "ChaosResist",
	"BlockChance", "SpellBlockChance", "TotalEHP", "MovementSpeedMod",
	"LifeRegenRecovery", "ManaRegenRecovery",
}

local function snapshot()
	local o, s = out(), { }
	for _, k in ipairs(KEY_STATS) do
		if type(o[k]) == "number" then s[k] = o[k] end
	end
	return s
end

local function delta(before, after)
	local d = { }
	for _, k in ipairs(KEY_STATS) do
		local a, b = before[k], after[k]
		if a ~= b and (a or b) then
			d[k] = { before = a, after = b }
		end
	end
	return d
end

-- Values of the given output keys (numbers only)
local function pickStats(o, keys)
	local s = { }
	for _, k in ipairs(keys) do
		if type(o[k]) == "number" then s[k] = o[k] end
	end
	return s
end

-- Compare chosen stats. Explicitly requested keys are always reported (even unchanged),
-- default keys only when they change. Keys missing in both outputs are listed separately.
local function compareStats(before, after, keys)
	local explicit = keys ~= nil
	keys = keys or KEY_STATS
	local b, a = pickStats(before, keys), pickStats(after, keys)
	local d, unknown = { }, { }
	for _, k in ipairs(keys) do
		local x, y = b[k], a[k]
		if x == nil and y == nil then
			if explicit then unknown[#unknown + 1] = k end
		elseif explicit or x ~= y then
			d[k] = { before = x, after = y, diff = (x and y) and (y - x) or nil }
		end
	end
	return d, #unknown > 0 and unknown or nil
end

-- Wrap a mutating action: recalc, and report key stat changes
local function mutate(fn)
	local before = snapshot()
	local result = fn() or { }
	recalc()
	result.changes = delta(before, snapshot())
	return result
end

local function sidebarStats()
	local list = { }
	local box = build.controls.statBox and build.controls.statBox.list or { }
	for _, line in ipairs(box) do
		local lhs, rhs = stripColors(line[1]), stripColors(line[2])
		if lhs and lhs ~= "" then
			list[#list + 1] = rhs and (lhs .. " " .. rhs) or lhs
		end
	end
	return list
end

local function findSlot(name)
	if not name then return nil end
	local lname = name:lower()
	for slotName, slot in pairs(build.itemsTab.slots) do
		if slotName:lower() == lname then return slot end
	end
end

-- A jewel in a tree socket only counts when the socket node is allocated
local function checkSocketAllocated(slot)
	if slot.nodeId and not build.spec.allocNodes[slot.nodeId] then
		error("jewel socket " .. slot.nodeId .. " is not allocated (alloc_nodes it first, see list_jewel_sockets)")
	end
end

local function itemSummary(item, slotName)
	return {
		id = item.id, name = item.name, base = item.baseName, rarity = item.rarity,
		type = item.type, slot = slotName,
	}
end

local function equippedSlotsByItem()
	local map = { }
	for slotName, slot in pairs(build.itemsTab.slots) do
		if slot.selItemId and slot.selItemId ~= 0 then
			map[slot.selItemId] = map[slot.selItemId] or { }
			table.insert(map[slot.selItemId], slotName)
		end
	end
	return map
end

local function nodeSummary(node)
	return {
		id = node.id, name = node.dn, type = node.type, allocated = node.alloc or false,
		ascendancy = node.ascendancyName, stats = node.sd,
		pathLength = node.pathDist ~= 1000 and node.pathDist or nil,
	}
end

local function resolveNode(ref)
	local spec = build.spec
	if type(ref) == "number" or (type(ref) == "string" and ref:match("^%d+$")) then
		return spec.nodes[tonumber(ref)]
	end
	local lref = tostring(ref):lower()
	local candidates = { }
	for _, node in pairs(spec.nodes) do
		if node.dn and node.dn:lower() == lref then
			candidates[#candidates + 1] = node
		end
	end
	-- With several equal names (e.g. small "Strength" nodes), take the closest one
	table.sort(candidates, function(a, b) return (a.pathDist or 1000) < (b.pathDist or 1000) end)
	return candidates[1], #candidates
end

local function socketGroupSummary(index, group)
	local gems = { }
	for _, gem in ipairs(group.gemList) do
		gems[#gems + 1] = {
			name = gem.nameSpec, level = gem.level, quality = gem.quality,
			enabled = gem.enabled, count = gem.count,
		}
	end
	return {
		index = index, label = group.label, slot = group.slot, enabled = group.enabled,
		source = group.source, isMain = (build.mainSocketGroup == index),
		displayLabel = stripColors(group.displayLabel), gems = gems,
	}
end

local function configVarDef(var)
	for _, def in ipairs(require("Modules.ConfigOptions")) do
		if def.var == var then return def end
	end
end

local function exportCode()
	local xml = build:SaveDB("code")
	return (common.base64.encode(Deflate(xml)):gsub("+", "-"):gsub("/", "_"))
end

local function decodeCode(code)
	code = code:gsub("^%s+", ""):gsub("%s+$", "")
	local xml = Inflate(common.base64.decode(code:gsub("-", "+"):gsub("_", "/")))
	if not xml or xml == "" then error("could not decode build code") end
	return xml
end

local function readFile(path)
	local fh = assert(io.open(path, "rb"))
	local data = fh:read("*a")
	fh:close()
	return data
end

local function gemList()
	return (build.data and build.data.gems) or data.gems
end

-- Same filter as SkillsTab:FindSkillGem: only gems that can be socketed by the player
local function isPlayerGem(g)
	local ge = g.grantedEffect
	return not g.uniqueTriggered and not (ge and (ge.fromItem or ge.fromTree))
end

local function isSupportGem(g)
	return (g.grantedEffect and g.grantedEffect.support or g.tags and g.tags.support) and true or false
end

-- Gem names that share a word (4+ letters) with a name PoB did not recognise
local function gemSuggestions(name)
	local words, res, seen = { }, { }, { }
	for w in tostring(name):lower():gmatch("%a+") do
		if #w >= 4 then words[#words + 1] = w end
	end
	for _, g in pairs(gemList()) do
		if isPlayerGem(g) and not seen[g.name] then
			local lname = g.name:lower()
			for _, w in ipairs(words) do
				if lname:find(w, 1, true) then
					seen[g.name] = true
					res[#res + 1] = g.name
					break
				end
			end
		end
	end
	table.sort(res)
	while #res > 10 do table.remove(res) end
	return res
end

---------------------------------------------------------------------------
-- Commands
---------------------------------------------------------------------------

local C = { }

function C.new_build(p)
	host.checkCanReplace(p)
	host.newBuild()
	build = host.getBuild()
	return C.get_build_info()
end

function C.load_build(p)
	host.checkCanReplace(p)
	if p.xml or p.code then
		host.loadXML(p.xml or decodeCode(p.code), p.name or "MCP build")
	elseif p.path then
		-- Fail early with a clear message instead of a PoB popup
		readFile(p.path)
		host.loadFile(p.path, p.name or p.path:match("([^/\\]+)%.xml$") or "MCP build")
	else
		error("give one of xml, code or path")
	end
	build = host.getBuild()
	recalc()
	return C.get_build_info()
end

function C.save_build(p)
	local xml = build:SaveDB(p.path or "mcp")
	if p.path then
		local fh = assert(io.open(p.path, "wb"))
		fh:write(xml)
		fh:close()
		local function norm(s) return s and s:gsub("\\", "/"):lower() end
		if build.dbFileName and norm(build.dbFileName) == norm(p.path) then
			-- Saved to the build's own file: PoB no longer shows it as unsaved
			build:ResetModFlags()
		end
	end
	local res = { path = p.path, code = exportCode() }
	if p.include_xml then res.xml = xml end
	return res
end

function C.get_build_info()
	local spec = build.spec
	local used, ascUsed, _, _, ws1, ws2, ws3 = spec:CountAllocNodes()
	local mainGroup = build.skillsTab.socketGroupList[build.mainSocketGroup]
	local activeSet = build.itemsTab.activeItemSet
	return {
		name = build.buildName,
		file = build.dbFileName,
		level = build.characterLevel,
		levelAutoMode = build.characterLevelAutoMode,
		class = spec.curClassName,
		ascendancy = spec.curAscendClassName,
		treeVersion = spec.treeVersion,
		passivePointsUsed = used,
		ascendancyPointsUsed = ascUsed,
		weaponSetPointsUsed = { ws1, ws2, ws3 },
		activeWeaponSet = activeSet and activeSet.weaponSet,
		mainSkillGroup = build.mainSocketGroup,
		mainSkill = mainGroup and stripColors(mainGroup.displayLabel) or nil,
		bandit = build.bandit,
	}
end

function C.get_stats(p)
	local o = out()
	local res = { sidebar = sidebarStats() }
	if p.keys then
		res.values = { }
		for _, k in ipairs(p.keys) do
			local v = o[k]
			if type(v) ~= "function" and type(v) ~= "userdata" then res.values[k] = v end
		end
	end
	if p.all then
		res.values = res.values or { }
		for k, v in pairs(o) do
			if type(v) == "number" or type(v) == "string" or type(v) == "boolean" then
				if not p.filter or k:lower():find(p.filter:lower(), 1, true) then
					res.values[k] = v
				end
			end
		end
	end
	if p.minion and build.calcsTab.mainEnv and build.calcsTab.mainEnv.minion then
		local mo = build.calcsTab.mainEnv.minion.output
		res.minion = { }
		for _, k in ipairs(KEY_STATS) do res.minion[k] = mo[k] end
	end
	return res
end

function C.set_level(p)
	return mutate(function()
		build.characterLevel = math.min(math.max(math.floor(tonumber(p.level)), 1), 100)
		build.characterLevelAutoMode = false
		build.configTab:UpdateLevel()
		build.controls.characterLevel:SetText(tostring(build.characterLevel))
		return { level = build.characterLevel }
	end)
end

function C.list_classes()
	local res = { }
	for classId, class in pairs(build.spec.tree.classes) do
		local asc = { }
		for ascId, a in pairs(class.classes) do
			if ascId ~= 0 then asc[#asc + 1] = { id = ascId, name = a.name } end
		end
		res[#res + 1] = { id = classId, name = class.name, ascendancies = asc }
	end
	table.sort(res, function(a, b) return a.id < b.id end)
	return { classes = res }
end

function C.set_class(p)
	return mutate(function()
		local spec = build.spec
		local classId
		for id, class in pairs(spec.tree.classes) do
			if class.name:lower() == tostring(p.class):lower() or tostring(id) == tostring(p.class) then classId = id end
		end
		if not classId then error("unknown class: " .. tostring(p.class)) end
		if classId ~= spec.curClassId then
			if spec:CountAllocNodes() > 0 and not p.reset_tree then
				-- Same rule as the GUI: changing class only keeps nodes if they stay connected
				spec:SelectClass(classId)
			else
				spec:ResetNodes()
				spec:SelectClass(classId)
			end
		end
		if p.ascendancy then
			local ascId
			for id, a in pairs(spec.curClass.classes) do
				if a.name:lower() == tostring(p.ascendancy):lower() or tostring(id) == tostring(p.ascendancy) then ascId = id end
			end
			if not ascId then error("unknown ascendancy for " .. spec.curClassName .. ": " .. tostring(p.ascendancy)) end
			spec:SelectAscendClass(ascId)
		end
		spec:AddUndoState()
		return { class = spec.curClassName, ascendancy = spec.curAscendClassName }
	end)
end

function C.search_nodes(p)
	local q = (p.query or ""):lower()
	local res = { }
	for _, node in pairs(build.spec.nodes) do
		if node.dn and not node.isProxy then
			local hit = node.dn:lower():find(q, 1, true)
			if not hit and p.search_stats ~= false then
				for _, line in ipairs(node.sd or { }) do
					if line:lower():find(q, 1, true) then hit = true break end
				end
			end
			if hit and (not p.type or (node.type or ""):lower() == p.type:lower())
				and (not p.unallocated_only or not node.alloc) then
				res[#res + 1] = nodeSummary(node)
			end
		end
	end
	table.sort(res, function(a, b) return (a.pathLength or 999) < (b.pathLength or 999) end)
	local limit = p.limit or 25
	local trimmed = { }
	for i = 1, math.min(limit, #res) do trimmed[i] = res[i] end
	return { total = #res, nodes = trimmed }
end

function C.list_allocated_nodes(p)
	local res = { }
	for _, node in pairs(build.spec.allocNodes) do
		if not p.notables_only or node.type == "Notable" or node.type == "Keystone" then
			res[#res + 1] = {
				id = node.id, name = node.dn, type = node.type, ascendancy = node.ascendancyName,
				weaponSet = (node.allocMode or 0) ~= 0 and node.allocMode or nil,
			}
		end
	end
	table.sort(res, function(a, b) return a.id < b.id end)
	return { count = #res, nodes = res }
end

-- weapon_set 1..3 allocates as weapon set passives (like the tree's weapon set mode); 0/nil = normal
function C.alloc_nodes(p)
	return mutate(function()
		local spec, done, failed = build.spec, { }, { }
		local mode = tonumber(p.weapon_set) or 0
		local maxSet = build.itemsTab:GetWeaponSetCount()
		if mode < 0 or mode > maxSet then error("weapon_set must be 0.." .. maxSet) end
		local prevMode = spec.allocMode
		for _, ref in ipairs(p.nodes) do
			local node = resolveNode(ref)
			if not node then
				failed[#failed + 1] = { node = ref, reason = "not found" }
			elseif node.alloc then
				done[#done + 1] = { id = node.id, name = node.dn, note = "already allocated", weaponSet = node.allocMode ~= 0 and node.allocMode or nil }
			elseif not node.path then
				failed[#failed + 1] = { node = ref, reason = "no path from allocated tree" }
			else
				local before = 0
				for _ in pairs(spec.allocNodes) do before = before + 1 end
				-- Ascendancy nodes are always global, same as in the GUI
				spec.allocMode = node.ascendancyName and 0 or mode
				spec:AllocNode(node)
				spec.allocMode = prevMode
				local after = 0
				for _ in pairs(spec.allocNodes) do after = after + 1 end
				if node.alloc then
					done[#done + 1] = { id = node.id, name = node.dn, pointsSpent = after - before, weaponSet = node.allocMode ~= 0 and node.allocMode or nil }
				else
					failed[#failed + 1] = { node = ref, reason = mode > 0
						and "allocation rejected (weapon set paths cannot start from the other set or pass through keystones/jewel sockets)"
						or "allocation rejected" }
				end
			end
		end
		spec.allocMode = prevMode
		spec:AddUndoState()
		local used = spec:CountAllocNodes()
		return { allocated = done, failed = failed, passivePointsUsed = used }
	end)
end

function C.dealloc_nodes(p)
	return mutate(function()
		local spec, done, failed = build.spec, { }, { }
		for _, ref in ipairs(p.nodes) do
			local node = resolveNode(ref)
			if node and node.alloc then
				spec:DeallocNode(node)
				done[#done + 1] = { id = node.id, name = node.dn }
			else
				failed[#failed + 1] = { node = ref, reason = node and "not allocated" or "not found" }
			end
		end
		spec:AddUndoState()
		return { deallocated = done, failed = failed, passivePointsUsed = spec:CountAllocNodes() }
	end)
end

function C.import_tree_url(p)
	return mutate(function()
		local err = build.spec:DecodeURL(p.url)
		if err then error(err) end
		build.spec:AddUndoState()
		return { class = build.spec.curClassName, ascendancy = build.spec.curAscendClassName }
	end)
end

function C.list_items()
	local equipped = equippedSlotsByItem()
	local items = { }
	for _, id in ipairs(build.itemsTab.itemOrderList) do
		local item = build.itemsTab.items[id]
		if item then
			local s = itemSummary(item)
			s.equippedIn = equipped[id]
			items[#items + 1] = s
		end
	end
	local slots = { }
	for slotName, slot in pairs(build.itemsTab.slots) do
		local item = build.itemsTab.items[slot.selItemId]
		-- Empty jewel/tree sockets are just noise
		if item or (not slot.nodeId and not slotName:find("Socket")) then
			slots[slotName] = item and item.name or false
		end
	end
	return { items = items, slots = slots }
end

function C.get_item(p)
	local item = build.itemsTab.items[tonumber(p.id)]
	if not item then error("no item with id " .. tostring(p.id)) end
	return { id = item.id, text = item:BuildRaw() }
end

function C.add_item(p)
	return mutate(function()
		local item = new("Item"):Item(p.text)
		if not item.base then error("PoB could not parse this item: unknown base type (use search_item_bases)") end
		item:NormaliseQuality()
		build.itemsTab:AddItem(item, true)
		local slotName
		if p.slot ~= false then
			local slot = findSlot(p.slot)
			if p.slot and not slot then error("unknown slot: " .. tostring(p.slot)) end
			if slot then checkSocketAllocated(slot) end
			if not slot then
				for _, s in ipairs(build.itemsTab.orderedSlots) do
					if not s.nodeId and s:IsShown() and build.itemsTab:IsItemValidForSlot(item, s.slotName) then
						if s.selItemId == 0 or not slot then slot = s end
						if s.selItemId == 0 then break end
					end
				end
			end
			if slot then
				if not build.itemsTab:IsItemValidForSlot(item, slot.slotName) then
					error("item is not valid for slot " .. slot.slotName)
				end
				slot:SetSelItemId(item.id)
				slotName = slot.slotName
			end
		end
		build.itemsTab:PopulateSlots()
		build.itemsTab:AddUndoState()
		return { item = itemSummary(item, slotName) }
	end)
end

function C.search_item_bases(p)
	local q = (p.query or ""):lower()
	local res = { }
	for name, list in pairs(data.itemBasesByName) do
		local base = list[1]
		if name:lower():find(q, 1, true) and (not p.type or (base.type or ""):lower() == p.type:lower()) then
			res[#res + 1] = {
				name = name, type = base.type, subType = base.subType, level = base.req and base.req.level,
				implicit = base.implicit, armour = base.armour, weapon = base.weapon,
			}
		end
	end
	table.sort(res, function(a, b) return (a.level or 0) > (b.level or 0) end)
	local trimmed = { }
	for i = 1, math.min(p.limit or 30, #res) do trimmed[i] = res[i] end
	return { total = #res, bases = trimmed }
end

function C.search_uniques(p)
	local q = (p.query or ""):lower()
	local res = { }
	for name, item in pairs(main.uniqueDB.list) do
		local hit = name:lower():find(q, 1, true) or (item.baseName or ""):lower():find(q, 1, true)
		if not hit and p.search_mods then
			for _, line in ipairs(item.explicitModLines or { }) do
				if line.line:lower():find(q, 1, true) then hit = true break end
			end
		end
		if hit and (not p.type or (item.type or ""):lower() == p.type:lower()) then
			local mods = { }
			for _, line in ipairs(item.explicitModLines or { }) do mods[#mods + 1] = line.line end
			res[#res + 1] = { name = name, base = item.baseName, type = item.type, mods = p.with_mods and mods or nil }
		end
	end
	table.sort(res, function(a, b) return a.name < b.name end)
	local trimmed = { }
	for i = 1, math.min(p.limit or 30, #res) do trimmed[i] = res[i] end
	return { total = #res, uniques = trimmed }
end

function C.add_unique(p)
	local item = main.uniqueDB.list[p.name]
	if not item then
		for name, it in pairs(main.uniqueDB.list) do
			if name:lower() == tostring(p.name):lower() then item = it end
		end
	end
	if not item then error("unique not found: " .. tostring(p.name) .. " (use search_uniques)") end
	return C.add_item({ text = item:BuildRaw(), slot = p.slot })
end

function C.equip_item(p)
	return mutate(function()
		local item = build.itemsTab.items[tonumber(p.id)]
		if not item then error("no item with id " .. tostring(p.id)) end
		local slot = findSlot(p.slot)
		if not slot then error("unknown slot: " .. tostring(p.slot)) end
		checkSocketAllocated(slot)
		if not build.itemsTab:IsItemValidForSlot(item, slot.slotName) then
			error("item is not valid for slot " .. slot.slotName)
		end
		slot:SetSelItemId(item.id)
		build.itemsTab:PopulateSlots()
		build.itemsTab:AddUndoState()
		return { item = itemSummary(item, slot.slotName) }
	end)
end

function C.unequip_slot(p)
	return mutate(function()
		local slot = findSlot(p.slot)
		if not slot then error("unknown slot: " .. tostring(p.slot)) end
		slot:SetSelItemId(0)
		build.itemsTab:PopulateSlots()
		build.itemsTab:AddUndoState()
		return { slot = slot.slotName }
	end)
end

function C.remove_item(p)
	return mutate(function()
		local item = build.itemsTab.items[tonumber(p.id)]
		if not item then error("no item with id " .. tostring(p.id)) end
		build.itemsTab:DeleteItem(item)
		return { removed = item.name }
	end)
end

function C.list_skills()
	local groups = { }
	for i, group in ipairs(build.skillsTab.socketGroupList) do
		groups[#groups + 1] = socketGroupSummary(i, group)
	end
	return { mainSocketGroup = build.mainSocketGroup, groups = groups }
end

-- text format (same as PoB's "copy skill group"):  "<Gem name> <level>/<quality> [DISABLED] <count>" per line
-- Optional lines: "Label: x", "Slot: Weapon 1"
function C.add_skill_group(p)
	return mutate(function()
		local text = p.text
		if not text and p.gems then
			local lines = { }
			if p.label then lines[#lines + 1] = "Label: " .. p.label end
			if p.slot then lines[#lines + 1] = "Slot: " .. p.slot end
			for _, g in ipairs(p.gems) do
				if type(g) == "string" then g = { name = g } end
				lines[#lines + 1] = string.format("%s %d/%d %s %d", g.name, g.level or 20, g.quality or 0,
					g.enabled == false and "DISABLED" or "", g.count or 1)
			end
			text = table.concat(lines, "\n")
		end
		local before = #build.skillsTab.socketGroupList
		build.skillsTab:PasteSocketGroup(text)
		local n = #build.skillsTab.socketGroupList
		if n == before then error("no valid gems parsed from text") end
		local group = build.skillsTab.socketGroupList[n]
		-- Report gems PoB did not recognise
		local unknown = { }
		build.skillsTab:ProcessSocketGroup(group)
		for _, gem in ipairs(group.gemList) do
			if not gem.gemData then
				unknown[#unknown + 1] = { name = gem.nameSpec, suggestions = gemSuggestions(gem.nameSpec) }
			end
		end
		if p.set_main then build.mainSocketGroup = n end
		return { index = n, unknownGems = unknown }
	end)
end

function C.update_skill_group(p)
	return mutate(function()
		local group = build.skillsTab.socketGroupList[tonumber(p.index)]
		if not group then error("no skill group " .. tostring(p.index)) end
		if p.enabled ~= nil then group.enabled = p.enabled end
		if p.label then group.label = p.label end
		if p.slot then group.slot = p.slot end
		if p.gems then
			for _, g in ipairs(p.gems) do
				local gem
				for _, cand in ipairs(group.gemList) do
					if cand.nameSpec:lower() == tostring(g.name):lower() then gem = cand end
				end
				if not gem then error("gem not in group: " .. tostring(g.name)) end
				if g.level then gem.level = g.level end
				if g.quality then gem.quality = g.quality end
				if g.enabled ~= nil then gem.enabled = g.enabled end
				if g.count then gem.count = g.count end
			end
		end
		if p.set_main then build.mainSocketGroup = tonumber(p.index) end
		build.skillsTab:ProcessSocketGroup(group)
		build.skillsTab:AddUndoState()
		return socketGroupSummary(tonumber(p.index), group)
	end)
end

function C.remove_skill_group(p)
	return mutate(function()
		local idx = tonumber(p.index)
		local group = build.skillsTab.socketGroupList[idx]
		if not group then error("no skill group " .. tostring(p.index)) end
		if group.source then error("this group comes from an item or node and cannot be removed") end
		table.remove(build.skillsTab.socketGroupList, idx)
		if build.mainSocketGroup >= idx and build.mainSocketGroup > 1 then
			build.mainSocketGroup = build.mainSocketGroup - 1
		end
		build.skillsTab:AddUndoState()
		return { removed = idx }
	end)
end

function C.set_main_skill(p)
	return mutate(function()
		local idx = tonumber(p.index)
		if not build.skillsTab.socketGroupList[idx] then error("no skill group " .. tostring(p.index)) end
		build.mainSocketGroup = idx
		local group = build.skillsTab.socketGroupList[idx]
		if p.active_skill then group.mainActiveSkill = tonumber(p.active_skill) end
		return { mainSocketGroup = idx }
	end)
end

function C.list_config(p)
	local filter = p.filter and p.filter:lower()
	local res = { }
	local input = build.configTab.input
	for _, def in ipairs(require("Modules.ConfigOptions")) do
		if def.var then
			local label = stripColors(def.label or "")
			if not filter or def.var:lower():find(filter, 1, true) or label:lower():find(filter, 1, true) then
				local e = { var = def.var, type = def.type, label = label, value = input[def.var], section = def.section }
				if def.list then
					e.options = { }
					for _, opt in ipairs(def.list) do e.options[#e.options + 1] = opt.val end
				end
				res[#res + 1] = e
			end
		end
	end
	if not p.all and not filter then
		-- Only the options that differ from default
		local changed = { }
		for _, e in ipairs(res) do if e.value ~= nil then changed[#changed + 1] = e end end
		res = changed
	end
	return { count = #res, options = res }
end

function C.set_config(p)
	return mutate(function()
		local input, applied = build.configTab.input, { }
		for var, value in pairs(p.values) do
			local def = configVarDef(var)
			if not def then error("unknown config var: " .. var .. " (use list_config with a filter)") end
			if value == json.null then value = nil end
			if def.type == "check" and value ~= nil then value = value == true or value == "true" or value == 1 end
			if (def.type == "count" or def.type == "integer" or def.type == "countAllowZero" or def.type == "float") and value ~= nil then
				value = tonumber(value)
			end
			input[var] = value
			applied[var] = value
		end
		build.configTab:UpdateControls()
		build.configTab:BuildModList()
		build.configTab:AddUndoState()
		return { applied = applied }
	end)
end

-- customMods is a box of its own on the Configuration tab, not an entry of ConfigOptions, so set_config does not know it
function C.set_custom_mods(p)
	return mutate(function()
		build.configTab.input.customMods = p.text
		build.configTab:UpdateControls()
		build.configTab:BuildModList()
		build.configTab:AddUndoState()
		return { customMods = p.text }
	end)
end

-- Run a calculation "what if" without changing the build: add mods temporarily
-- Copy of the numeric output values (the output table is replaced on recalculation)
local function copyOutput()
	local c = { }
	for k, v in pairs(out()) do
		if type(v) == "number" then c[k] = v end
	end
	return c
end

function C.what_if(p)
	local before = copyOutput()
	local old = build.configTab.input.customMods
	build.configTab.input.customMods = (old and old ~= "" and (old .. "\n") or "") .. p.mods
	build.configTab:BuildModList()
	recalc()
	local after = copyOutput()
	build.configTab.input.customMods = old
	build.configTab:BuildModList()
	recalc()
	local changes, unknown = compareStats(before, after, p.stats)
	return { changes = changes, unknownStats = unknown }
end

-- Compare an item against what is equipped, without changing the build (same calculation as PoB's item tooltip)
function C.compare_item(p)
	local itemsTab = build.itemsTab
	local item
	if p.id then
		item = itemsTab.items[tonumber(p.id)]
		if not item then error("no item with id " .. tostring(p.id)) end
	elseif p.text then
		item = new("Item"):Item(p.text)
	elseif p.unique then
		local u = main.uniqueDB.list[p.unique]
		if not u then
			for name, it in pairs(main.uniqueDB.list) do
				if name:lower() == tostring(p.unique):lower() then u = it end
			end
		end
		if not u then error("unique not found: " .. tostring(p.unique) .. " (use search_uniques)") end
		item = new("Item"):Item(u:BuildRaw())
	else
		error("give one of text, id or unique")
	end
	if not item.base then error("PoB could not parse this item: unknown base type (use search_item_bases)") end
	item:NormaliseQuality()
	itemsTab:UpdateSockets()

	local slots = { }
	if p.slot then
		local slot = findSlot(p.slot)
		if not slot then error("unknown slot: " .. tostring(p.slot)) end
		if not itemsTab:IsItemValidForSlot(item, slot.slotName) then error("item is not valid for slot " .. slot.slotName) end
		slots[1] = slot
	else
		-- Same slot selection as the item tooltip: valid, active weapon set, shown
		local weaponSet = build.calcsTab.mainEnv and build.calcsTab.mainEnv.weaponSet or itemsTab.activeItemSet.weaponSet
		for slotName, slot in pairs(itemsTab.slots) do
			if itemsTab:IsItemValidForSlot(item, slotName) and not slot.inactive
				and (not slot.weaponSet or slot.weaponSet == weaponSet) and (slot.weaponSet or slot:IsShown()) then
				slots[#slots + 1] = slot
			end
		end
		table.sort(slots, function(a, b) return a.slotName < b.slotName end)
	end
	if #slots == 0 then error("no slot in the build can hold this item") end

	local useFullDPS = false
	for _, k in ipairs(p.stats or { }) do if k == "FullDPS" then useFullDPS = true end end
	local calcFunc, calcBase = build.calcsTab:GetMiscCalculator()
	if useFullDPS then calcBase = calcFunc({ }, true) end
	local res = { item = { name = item.name, base = item.baseName, rarity = item.rarity }, slots = { } }
	for _, slot in ipairs(slots) do
		local current = itemsTab.items[slot.selItemId]
		local output = calcFunc({ repSlotName = slot.slotName, repItem = item ~= current and item or nil }, useFullDPS)
		local changes, unknown = compareStats(calcBase, output, p.stats)
		res.unknownStats = unknown
		res.slots[#res.slots + 1] = {
			slot = slot.slotName,
			replaces = current and current.name or false,
			removesItem = item == current or nil,
			changes = changes,
		}
	end
	return res
end

function C.search_gems(p)
	local words = { }
	for w in (p.query or ""):lower():gmatch("%S+") do words[#words + 1] = w end
	local res, seen = { }, { }
	for _, g in pairs(gemList()) do
		if isPlayerGem(g) and not seen[g.name] then
			local ge = g.grantedEffect
			local support = isSupportGem(g)
			local hay = (g.name .. " " .. (g.tagString or "")):lower()
			if p.search_description and ge and ge.description then hay = hay .. " " .. ge.description:lower() end
			local hit = true
			for _, w in ipairs(words) do
				if not hay:find(w, 1, true) then hit = false break end
			end
			if hit and (p.kind == nil or (p.kind == "support") == support) then
				seen[g.name] = true
				res[#res + 1] = {
					name = g.name, support = support, gemType = g.gemType, tags = g.tagString,
					tier = g.Tier, maxLevel = g.naturalMaxLevel,
					requires = { str = g.reqStr, dex = g.reqDex, int = g.reqInt },
					description = p.with_description and ge and ge.description or nil,
				}
			end
		end
	end
	table.sort(res, function(a, b) return a.name < b.name end)
	local trimmed = { }
	for i = 1, math.min(p.limit or 30, #res) do trimmed[i] = res[i] end
	return { total = #res, gems = trimmed }
end

function C.set_active_weapon_set(p)
	return mutate(function()
		local set = tonumber(p.set)
		local count = build.itemsTab:GetWeaponSetCount()
		if not set or set < 1 or set > count then error("weapon set must be 1.." .. count) end
		build.itemsTab.activeItemSet.weaponSet = set
		build.itemsTab:AddUndoState()
		return { activeWeaponSet = set }
	end)
end

function C.list_jewel_sockets(p)
	local res = { }
	for nodeId, slot in pairs(build.itemsTab.sockets) do
		local node = build.spec.nodes[nodeId]
		local allocated = build.spec.allocNodes[nodeId] ~= nil
		if allocated or p.include_unallocated then
			local item = build.itemsTab.items[slot.selItemId]
			res[#res + 1] = {
				slot = slot.slotName, nodeId = nodeId, name = node and node.dn, allocated = allocated,
				jewel = item and item.name or false, jewelId = item and item.id or nil,
				pathLength = (not allocated and node and node.pathDist ~= 1000) and node.pathDist or nil,
			}
		end
	end
	table.sort(res, function(a, b)
		if a.allocated ~= b.allocated then return a.allocated end
		return (a.pathLength or 999) < (b.pathLength or 999)
	end)
	local trimmed = { }
	for i = 1, math.min(p.limit or 40, #res) do trimmed[i] = res[i] end
	return { total = #res, sockets = trimmed }
end

-- Whole-build restore points, kept in memory of the worker (lost when the server restarts)
local snapshots = { }

function C.snapshot_build(p)
	local name = p.name or "default"
	snapshots[name] = {
		xml = build:SaveDB(build.dbFileName or "mcp"),
		buildName = build.buildName, dbFileName = build.dbFileName, time = os.date("%H:%M:%S"),
	}
	return C.list_snapshots()
end

function C.list_snapshots()
	local list = { }
	for name, s in pairs(snapshots) do list[#list + 1] = { name = name, build = s.buildName, time = s.time } end
	table.sort(list, function(a, b) return a.name < b.name end)
	return { snapshots = list }
end

function C.restore_snapshot(p)
	local name = p.name or "default"
	local s = snapshots[name]
	if not s then error("no snapshot named " .. name .. " (use list_snapshots)") end
	local before = copyOutput()
	host.loadXML(s.xml, s.buildName)
	build = host.getBuild()
	build.dbFileName = s.dbFileName
	-- The restored state is not what is in the file
	build.modFlag = true
	recalc()
	local res = C.get_build_info()
	res.changes = compareStats(before, copyOutput())
	return res
end

function C.delete_snapshot(p)
	if not snapshots[p.name] then error("no snapshot named " .. tostring(p.name)) end
	snapshots[p.name] = nil
	return C.list_snapshots()
end

function C.undo_tree()
	return mutate(function() build.spec:Undo() return { } end)
end

-- Escape hatch: run arbitrary Lua inside PoB (full access to `build`, `data`, `main` ...)
function C.eval_lua(p)
	local fn, err = loadstring(p.code, "=eval")
	if not fn then error(err) end
	-- `build` is not a global in the PoB app
	setfenv(fn, setmetatable({ build = build }, { __index = _G, __newindex = _G }))
	local before = snapshot()
	local ret = { n = 0 }
	local function pack(...) ret = { n = select("#", ...), ... } end
	pack(pcall(fn))
	if not ret[1] then error(ret[2]) end
	if p.recalc ~= false then recalc() end
	local function conv(v, depth)
		depth = depth or 0
		local t = type(v)
		if t == "table" then
			if depth >= (p.depth or 2) then return "<table>" end
			local r, n = { }, 0
			for k, val in pairs(v) do
				n = n + 1
				if n > 200 then r["..."] = "truncated" break end
				r[tostring(k)] = conv(val, depth + 1)
			end
			return r
		elseif t == "function" or t == "userdata" or t == "thread" then
			return "<" .. t .. ">"
		end
		return v
	end
	local results = { }
	-- Keep nil results in place (json null)
	for i = 2, ret.n do results[i - 1] = ret[i] == nil and json.null or conv(ret[i]) end
	return { results = results, changes = delta(before, snapshot()) }
end

---------------------------------------------------------------------------
-- Entry point
---------------------------------------------------------------------------

-- Commands that work without an open build
local NO_BUILD_NEEDED = { load_build = true, new_build = true, list_snapshots = true, delete_snapshot = true, restore_snapshot = true }

local M = { }

function M.setHost(h)
	host = h
end

function M.dispatch(requestJson)
	local req, _, err = json.decode(requestJson, 1, json.null)
	if not req then
		return json.encode({ ok = false, error = "bad request json: " .. tostring(err) })
	end
	local cmd = C[req.cmd]
	if not cmd then
		return json.encode({ ok = false, error = "unknown command: " .. tostring(req.cmd) })
	end
	build = host.getBuild()
	if not build and not NO_BUILD_NEEDED[req.cmd] then
		return json.encode({ ok = false, error = "no build is open in PoB (open one, or use load_build / new_build)" })
	end
	local ok, res = xpcall(function() return cmd(req.params or { }) end, debug.traceback)
	if not ok then
		local msg = stripColors(tostring(res))
		if not (req.params and req.params.debug) then
			-- Keep only the message, without traceback and file prefix
			msg = msg:gsub("\nstack traceback:.*$", ""):gsub("^[^\n]-bridge/[%w_]+%.lua:%d+: ", "")
		end
		return json.encode({ ok = false, error = msg })
	end
	local popup = host.afterCall and host.afterCall()
	if popup then
		return json.encode({ ok = false, error = stripColors(popup) })
	end
	return json.encode({ ok = true, result = res }, { exception = function(reason, value) return "<" .. type(value) .. ">" end })
end

return M
