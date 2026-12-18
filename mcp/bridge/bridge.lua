-- PoB MCP bridge
-- Runs inside PoB's own LuaJIT (runtime/lua51.dll), on top of src/HeadlessWrapper.lua.
-- Exposes one global entry point, `pob_call(jsonRequest) -> jsonResponse`, that the
-- Node MCP server calls. The commands themselves live in commands.lua (shared with live.lua).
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

-- Headless runs in dev mode, where switching builds auto-saves the old build into its file.
-- The bridge must only write files on an explicit save_build.
main.disableDevAutoSave = true

-- Undo the headless stubs that would break round-trips
dofile(root .. "/mcp/bridge/zlib.lua")

---------------------------------------------------------------------------
-- Headless host
---------------------------------------------------------------------------

local commands = dofile(root .. "/mcp/bridge/commands.lua")

local function readAll(path)
	local fh = assert(io.open(path, "rb"))
	local data = fh:read("*a")
	fh:close()
	return data
end

commands.setHost({
	name = "headless",
	getBuild = function() return build end,
	recalc = function()
		build.buildFlag = true
		runCallback("OnFrame")
	end,
	newBuild = function() newBuild() end,
	loadXML = function(xml, name) loadBuildFromXML(xml, name) end,
	loadFile = function(path, name)
		loadBuildFromXML(readAll(path), name)
		build.dbFileName = path
	end,
	-- The headless instance holds nothing the user could lose
	checkCanReplace = function() end,
	afterCall = function()
		-- PoB can show error popups instead of throwing; surface them
		local msg = __mainObject__.promptMsg
		__mainObject__.promptMsg = nil
		return msg
	end,
})

pob_call = commands.dispatch

newBuild()
print("bridge ready")
