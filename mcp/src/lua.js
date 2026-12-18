// Minimal binding to Path of Building's own LuaJIT (runtime/lua51.dll) via koffi.
// Using PoB's DLL means the native modules it ships (lua-utf8.dll, lzip.dll, socket.dll ...)
// and the exact LuaJIT version PoB runs on are used, with no extra install.
import koffi from 'koffi';
import path from 'node:path';

const LUA_GLOBALSINDEX = -10002; // LuaJIT / Lua 5.1

export function loadLua(runtimeDir) {
  const lib = koffi.load(path.join(runtimeDir, 'lua51.dll'));
  const L_t = koffi.pointer('lua_State', koffi.opaque());
  const sizeOut = koffi.out(koffi.pointer('size_t'));
  const api = {
    newstate: lib.func('luaL_newstate', L_t, []),
    openlibs: lib.func('luaL_openlibs', 'void', [L_t]),
    close: lib.func('lua_close', 'void', [L_t]),
    loadbuffer: lib.func('luaL_loadbuffer', 'int', [L_t, 'const char *', 'size_t', 'const char *']),
    pcall: lib.func('lua_pcall', 'int', [L_t, 'int', 'int', 'int']),
    gettop: lib.func('lua_gettop', 'int', [L_t]),
    settop: lib.func('lua_settop', 'void', [L_t, 'int']),
    getfield: lib.func('lua_getfield', 'void', [L_t, 'int', 'const char *']),
    pushlstring: lib.func('lua_pushlstring', 'void', [L_t, 'const char *', 'size_t']),
    tolstring: lib.func('lua_tolstring', 'void *', [L_t, 'int', sizeOut]),
  };

  const L = api.newstate();
  api.openlibs(L);

  function popString(idx) {
    const len = [0];
    const ptr = api.tolstring(L, idx, len);
    if (!ptr) return null;
    return Buffer.from(koffi.decode(ptr, koffi.array('uint8_t', Number(len[0])))).toString('utf8');
  }

  return {
    /** Run a chunk of Lua source; throws on error. */
    exec(code, chunkName = '=bridge') {
      const buf = Buffer.from(code, 'utf8');
      const top = api.gettop(L);
      let rc = api.loadbuffer(L, buf, buf.length, chunkName);
      if (rc === 0) rc = api.pcall(L, 0, 0, 0);
      if (rc !== 0) {
        const msg = popString(-1);
        api.settop(L, top);
        throw new Error(msg || `Lua error ${rc}`);
      }
      api.settop(L, top);
    },
    /** Call global function `name` with one string argument, return its string result. */
    callString(name, arg) {
      const top = api.gettop(L);
      api.getfield(L, LUA_GLOBALSINDEX, name);
      const buf = Buffer.from(arg, 'utf8');
      api.pushlstring(L, buf, buf.length);
      const rc = api.pcall(L, 1, 1, 0);
      const out = popString(-1);
      api.settop(L, top);
      if (rc !== 0) throw new Error(out || `Lua error ${rc}`);
      return out;
    },
    close() { api.close(L); },
  };
}
