-- PoB MCP bridge
-- Runs inside PoB's own LuaJIT (runtime/lua51.dll), on top of src/HeadlessWrapper.lua.
-- Exposes one global entry point, `pob_call(jsonRequest) -> jsonResponse`, that the
-- Node MCP server calls. Nothing in src/ is modified: everything here only uses PoB's
-- public-ish Lua objects (build, build.spec, build.itemsTab, build.skillsTab, build.configTab).
--
-- Expected globals set by the host before this file runs:
--   POB_ROOT  absolute path of the repository root (forward slashes)

local root = assert(POB_ROOT, "POB_ROOT not set")
package.path = root .. "/runtime/lua/?.lua;" .. root .. "/runtime/lua/?/init.lua;" .. package.path
package.cpath = root .. "/runtime/?.dll;" .. package.cpath

-- Lua's stdout is shared with the host process; keep it clean and send logs to stderr.
function print(...)
	local parts = { }
	for i = 1, select("#", ...) do parts[i] = tostring((select(i, ...))) end
	io.stderr:write("[pob] ", table.concat(parts, " "), "\n")
	io.stderr:flush()
end
-- HeadlessWrapper calls io.read() when startup fails; never block on stdin.
io.read = function() return nil end
-- Main.lua reads the command line arguments table.
arg = arg or { }

local f = assert(loadfile("HeadlessWrapper.lua"))
f()
if __mainObject__.promptMsg then
	error("PoB failed to start: " .. tostring(__mainObject__.promptMsg))
end

local json = require("dkjson")

-- Undo the headless stubs that would break round-trips
dofile(root .. "/mcp/bridge/zlib.lua")

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function stripColors(s)
	if type(s) ~= "string" then return s end
	return (s:gsub("%^x%x%x%x%x%x%x", ""):gsub("%^%d", ""))
end

local function recalc()
	build.buildFlag = true
	runCallback("OnFrame")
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

---------------------------------------------------------------------------
-- Commands
---------------------------------------------------------------------------

local C = { }

function C.new_build()
	newBuild()
	return C.get_build_info()
end

function C.load_build(p)
	local xml
	if p.xml then
		xml = p.xml
	elseif p.code then
		xml = decodeCode(p.code)
	elseif p.path then
		xml = readFile(p.path)
	else
		error("give one of xml, code or path")
	end
	loadBuildFromXML(xml, p.name or (p.path and p.path:match("([^/\\]+)%.xml$")) or "MCP build")
	if p.path then build.dbFileName = p.path end
	recalc()
	return C.get_build_info()
end

function C.save_build(p)
	local xml = build:SaveDB(p.path or "mcp")
	if p.path then
		local fh = assert(io.open(p.path, "wb"))
		fh:write(xml)
		fh:close()
	end
	local res = { path = p.path, code = exportCode() }
	if p.include_xml then res.xml = xml end
	return res
end

function C.get_build_info()
	local spec = build.spec
	local used, ascUsed = spec:CountAllocNodes()
	local mainGroup = build.skillsTab.socketGroupList[build.mainSocketGroup]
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
			res[#res + 1] = { id = node.id, name = node.dn, type = node.type, ascendancy = node.ascendancyName }
		end
	end
	table.sort(res, function(a, b) return a.id < b.id end)
	return { count = #res, nodes = res }
end

function C.alloc_nodes(p)
	return mutate(function()
		local spec, done, failed = build.spec, { }, { }
		for _, ref in ipairs(p.nodes) do
			local node = resolveNode(ref)
			if not node then
				failed[#failed + 1] = { node = ref, reason = "not found" }
			elseif node.alloc then
				done[#done + 1] = { id = node.id, name = node.dn, note = "already allocated" }
			elseif not node.path then
				failed[#failed + 1] = { node = ref, reason = "no path from allocated tree" }
			else
				local pathLen = #node.path
				spec:AllocNode(node)
				if node.alloc then
					done[#done + 1] = { id = node.id, name = node.dn, pointsSpent = pathLen }
				else
					failed[#failed + 1] = { node = ref, reason = "allocation rejected" }
				end
			end
		end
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
			if not gem.gemData then unknown[#unknown + 1] = gem.nameSpec end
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

function C.set_custom_mods(p)
	return C.set_config({ values = { customMods = p.text } })
end

-- Run a calculation "what if" without changing the build: add mods temporarily
function C.what_if(p)
	local before = snapshot()
	local old = build.configTab.input.customMods
	build.configTab.input.customMods = (old and old ~= "" and (old .. "\n") or "") .. p.mods
	build.configTab:BuildModList()
	recalc()
	local after = snapshot()
	build.configTab.input.customMods = old
	build.configTab:BuildModList()
	recalc()
	return { changes = delta(before, after) }
end

function C.undo_tree()
	return mutate(function() build.spec:Undo() return { } end)
end

-- Escape hatch: run arbitrary Lua inside PoB (full access to `build`, `data`, `main` ...)
function C.eval_lua(p)
	local fn, err = loadstring(p.code, "=eval")
	if not fn then error(err) end
	local before = snapshot()
	local ret = { pcall(fn) }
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
	for i = 2, select("#", unpack(ret)) do results[#results + 1] = conv(ret[i]) end
	return { results = results, changes = delta(before, snapshot()) }
end

---------------------------------------------------------------------------
-- Entry point
---------------------------------------------------------------------------

function pob_call(requestJson)
	local req, _, err = json.decode(requestJson, 1, json.null)
	if not req then
		return json.encode({ ok = false, error = "bad request json: " .. tostring(err) })
	end
	local cmd = C[req.cmd]
	if not cmd then
		return json.encode({ ok = false, error = "unknown command: " .. tostring(req.cmd) })
	end
	local ok, res = xpcall(function() return cmd(req.params or { }) end, debug.traceback)
	if not ok then
		local msg = stripColors(tostring(res))
		if not (req.params and req.params.debug) then
			-- Keep only the message, without traceback and bridge file prefix
			msg = msg:gsub("\nstack traceback:.*$", ""):gsub("^[^\n]-bridge%.lua:%d+: ", "")
		end
		return json.encode({ ok = false, error = msg })
	end
	-- PoB can show error popups instead of throwing; surface them
	if __mainObject__.promptMsg then
		local msg = stripColors(__mainObject__.promptMsg)
		__mainObject__.promptMsg = nil
		return json.encode({ ok = false, error = msg })
	end
	return json.encode({ ok = true, result = res }, { exception = function(reason, value) return "<" .. type(value) .. ">" end })
end

newBuild()
print("bridge ready")
