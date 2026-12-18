-- PoB MCP live hook
-- Loaded by src/Launch.lua when PoB runs from this repository (dev mode). Lets the MCP server
-- read and change the build that is open in the PoB window, over a local TCP socket.
--
-- Protocol: one JSON object per line.
--   request:  {"token": "...", "id": 1, "cmd": "get_stats", "params": {...}}
--   response: {"id": 1, "response": {"ok": true, "result": ...}}
-- The token is random per PoB start and written to mcp/.live-token; requests without it are refused.
-- One request is handled per frame, before PoB draws, so the window shows the result right away.

-- The headless wrapper and the busted tests also run Launch.lua: nothing to do there
if __callbackTable__ then return end

local root = GetScriptPath() .. "/.."
local PORT = tonumber(os.getenv("POB_LIVE_PORT") or "") or 47913
local TOKEN_FILE = root .. "/mcp/.live-token"
local MAX_LINE = 64 * 1024 * 1024

local socket = require("socket")
local json = require("dkjson")
local commands = dofile(root .. "/mcp/bridge/commands.lua")

-- Like the installed app: never write a build into its file unless the user (or save_build) saves it.
-- Dev mode would otherwise auto-save the open build whenever another one is opened.
main.disableDevAutoSave = true

-- Dev mode keeps builds next to the scripts (src/Builds). Use the normal builds folder instead,
-- unless a folder was chosen in the options.
if main.buildPath == main.defaultBuildPath and GetUserPath then
	local userPath = GetUserPath()
	if userPath then
		main.buildPath = userPath .. "/Path of Building (PoE2)/Builds/"
		MakeDir(main.buildPath)
	end
end

---------------------------------------------------------------------------
-- Host for commands.lua
---------------------------------------------------------------------------

local function openBuild()
	local b = main.modes["BUILD"]
	if main.mode == "BUILD" and b and b.targetVersion then
		return b
	end
end

-- Apply a pending mode change now (same steps as the start of main:OnFrame),
-- so a newly opened build is ready before the command returns
local function applyModeChange()
	while main.newMode do
		if main.mode then
			main:CallMode("Shutdown")
		end
		main.mode = main.newMode
		main.newMode = nil
		main:CallMode("Init", unpack(main.newModeArgs))
		if main.newModeChangeToTree then
			main.modes[main.mode].viewMode = "TREE"
		end
		main.newModeChangeToTree = false
	end
	if not openBuild() then
		error("PoB did not open the build (it may need converting to the current tree version: open it in PoB once)")
	end
end

commands.setHost({
	name = "app",
	getBuild = openBuild,
	-- Same steps as the buildFlag block in buildMode:OnFrame
	recalc = function()
		local b = main.modes["BUILD"]
		wipeGlobalCache()
		b.outputRevision = b.outputRevision + 1
		b.buildFlag = false
		b.calcsTab:BuildOutput()
		b:RefreshStatList()
		b.configTab.calcFunc, b.configTab.calcBase = b.calcsTab:GetMiscCalculator()
	end,
	newBuild = function()
		main:SetMode("BUILD", false, "Unnamed build")
		applyModeChange()
	end,
	loadXML = function(xml, name)
		main:SetMode("BUILD", false, name, xml)
		applyModeChange()
	end,
	loadFile = function(path, name)
		main:SetMode("BUILD", path, name)
		applyModeChange()
	end,
	checkCanReplace = function(p)
		local b = openBuild()
		if b and b.unsaved and not p.discard_unsaved then
			error("the build open in PoB has unsaved changes: save it in PoB first, or pass discard_unsaved=true")
		end
	end,
})

---------------------------------------------------------------------------
-- Socket server
---------------------------------------------------------------------------

local function newToken()
	math.randomseed(os.time() + math.floor(os.clock() * 1000000))
	local t = { }
	for i = 1, 32 do t[i] = string.format("%x", math.random(0, 15)) end
	return table.concat(t)
end

local server, token
local clients = { }

local function start()
	server = socket.tcp4 and socket.tcp4() or socket.tcp()
	server:setoption("reuseaddr", false)
	local ok, err = server:bind("127.0.0.1", PORT)
	if not ok then
		server:close()
		server = nil
		return nil, "port " .. PORT .. " in use (" .. tostring(err) .. "), is another PoB with the MCP hook running?"
	end
	server:listen(4)
	server:settimeout(0)
	token = newToken()
	local fh = io.open(TOKEN_FILE, "w")
	if not fh then
		server:close()
		server = nil
		return nil, "cannot write " .. TOKEN_FILE
	end
	fh:write(token)
	fh:close()
	return true
end

local function send(client, text)
	client.sock:settimeout(10)
	client.sock:send(text .. "\n")
	client.sock:settimeout(0)
end

local function handle(client, line)
	local req = json.decode(line, 1, json.null)
	if type(req) ~= "table" or req.token ~= token then
		-- Not our client (or a stale token): refuse and hang up
		send(client, json.encode({ id = type(req) == "table" and req.id or nil, response = { ok = false, error = "bad token" } }))
		return false
	end
	local response = commands.dispatch(json.encode({ cmd = req.cmd, params = req.params }))
	send(client, '{"id":' .. json.encode(req.id) .. ',"response":' .. response .. '}')
	return true
end

local function poll()
	local sock = server:accept()
	if sock then
		sock:settimeout(0)
		clients[#clients + 1] = { sock = sock, buf = "" }
	end
	for i = #clients, 1, -1 do
		local client = clients[i]
		local line, err, partial = client.sock:receive("*l")
		local keep = true
		if line then
			line = client.buf .. line
			client.buf = ""
			keep = handle(client, line)
		elseif err == "timeout" then
			client.buf = client.buf .. (partial or "")
			keep = #client.buf <= MAX_LINE
		else
			keep = false
		end
		if not keep then
			client.sock:close()
			table.remove(clients, i)
		end
	end
end

local ok, err = start()
if not ok then
	ConPrintf("MCP live hook not started: %s", tostring(err))
	return
end
ConPrintf("MCP live hook listening on 127.0.0.1:%d", PORT)

---------------------------------------------------------------------------
-- Keep frames running in the background
---------------------------------------------------------------------------
-- SimpleGraphic (ui_main.cpp, ui_main_c::Frame) skips OnFrame while the window is not active and the
-- cursor is not over it, unless a coroutine is yielded (Common.lua lists them in coroutine._list).
-- So without help, requests wait until the user clicks into PoB. A coroutine that stays yielded keeps
-- OnFrame running. Each frame redraws the window, so while PoB is in the background the hook waits on
-- its sockets for up to BACKGROUND_WAIT seconds per frame: a request wakes it at once, otherwise PoB
-- draws about two frames per second (a fast wait of 0.1 s cost ~12 % of a core when idle).
-- The longer the wait, the later PoB reacts when the user comes back to it (at most this long).
local BACKGROUND_WAIT = 0.5

local ffi = require("ffi")
ffi.cdef[[
	void* GetForegroundWindow(void);
	unsigned long GetWindowThreadProcessId(void* hWnd, unsigned long* lpdwProcessId);
	unsigned long GetCurrentProcessId(void);
]]
local user32 = ffi.load("user32")
local ownPid = ffi.C.GetCurrentProcessId()
local fgPid = ffi.new("unsigned long[1]")

local function isForeground()
	local hwnd = user32.GetForegroundWindow()
	if hwnd == nil then return false end
	user32.GetWindowThreadProcessId(hwnd, fgPid)
	return fgPid[0] == ownPid
end

local function isCursorOverWindow()
	local x, y = GetCursorPos()
	local w, h = GetScreenSize()
	return x >= 0 and y >= 0 and x < w and y < h
end

local keepAlive = coroutine.create(function() while true do coroutine.yield() end end)
coroutine.resume(keepAlive)

-- True if PoB itself has work in a coroutine (it then runs at full frame rate, as without the hook)
local function otherCoroutineActive()
	for co in pairs(coroutine._list()) do
		if co ~= keepAlive and coroutine.status(co) == "suspended" then
			return true
		end
	end
	return false
end

local function waitInBackground()
	if isForeground() or isCursorOverWindow() or otherCoroutineActive() then
		return
	end
	local socks = { server }
	for _, client in ipairs(clients) do
		socks[#socks + 1] = client.sock
	end
	socket.select(socks, nil, BACKGROUND_WAIT)
end

---------------------------------------------------------------------------
-- Keep the quest rewards on character import
---------------------------------------------------------------------------
-- The character import sets every quest reward on the Configuration tab from the quest stats the
-- account API sends. When none of them match PoB's quest list (as with the 1.0 characters), it clears
-- every reward the user picked by hand. Then the picks from before the import are put back.
-- The stats of the last import are written to mcp/.last-quest-stats.json to see why nothing matched.
local QUEST_STATS_FILE = root .. "/mcp/.last-quest-stats.json"

local function questVars()
	local vars = {}
	for _, quest in ipairs(data.questRewards or {}) do
		if quest.useConfig == true then
			vars[#vars + 1] = "quest" .. quest.Description .. quest.Area .. quest.Info
		end
	end
	return vars
end

local function anyQuestSet(input, vars)
	for _, var in ipairs(vars) do
		local value = input[var]
		if value ~= nil and value ~= false and value ~= "None" then
			return true
		end
	end
	return false
end

local importPatched = false
local function patchImport()
	local class = common.classes.ImportTab
	if importPatched or not class then return end
	importPatched = true
	local orig = class.ImportQuestRewardConfig
	class.ImportQuestRewardConfig = function(self, questStats)
		local file = io.open(QUEST_STATS_FILE, "w")
		if file then
			file:write(json.encode(questStats or {}, { indent = true }))
			file:close()
		end
		local configTab = self.build.configTab
		local vars = questVars()
		local before = {}
		for _, var in ipairs(vars) do before[var] = configTab.input[var] end
		orig(self, questStats)
		if anyQuestSet(before, vars) and not anyQuestSet(configTab.input, vars) then
			for _, var in ipairs(vars) do configTab.input[var] = before[var] end
			configTab:BuildModList()
			configTab:UpdateControls()
			configTab.modFlag = true
			self.build.buildFlag = true
			ConPrintf("MCP live hook: the import matched no quest reward, kept the ones picked before")
		end
	end
end

local origOnFrame = launch.OnFrame
function launch:OnFrame()
	local pollOk, pollErr = pcall(function()
		patchImport()
		waitInBackground()
		poll()
	end)
	if not pollOk then
		ConPrintf("MCP live hook error: %s", tostring(pollErr))
	end
	return origOnFrame(self)
end

local origOnExit = launch.OnExit
function launch:OnExit()
	for _, client in ipairs(clients) do client.sock:close() end
	server:close()
	os.remove(TOKEN_FILE)
	return origOnExit(self)
end
