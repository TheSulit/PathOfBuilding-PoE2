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

local origOnFrame = launch.OnFrame
function launch:OnFrame()
	local pollOk, pollErr = pcall(poll)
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
