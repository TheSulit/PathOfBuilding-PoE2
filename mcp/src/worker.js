// Child process that hosts PoB's LuaJIT and the bridge. Talks to the parent over Node IPC,
// so anything PoB or LuaJIT prints to stdout cannot corrupt the MCP stdio channel.
import path from 'node:path';
import { loadLua } from './lua.js';

const root = path.resolve(import.meta.dirname, '..', '..').replaceAll('\\', '/');

let lua;
try {
  process.chdir(path.join(root, 'src'));
  lua = loadLua(path.join(root, 'runtime'));
  lua.exec(`POB_ROOT = ${JSON.stringify(root)}`);
  lua.exec(`dofile(POB_ROOT .. "/mcp/bridge/bridge.lua")`, '=boot');
  process.send({ type: 'ready' });
} catch (err) {
  process.send({ type: 'fatal', error: String(err?.message ?? err) });
  process.exit(1);
}

process.on('message', (msg) => {
  if (msg?.type !== 'call') return;
  let response;
  try {
    response = JSON.parse(lua.callString('pob_call', JSON.stringify({ cmd: msg.cmd, params: msg.params ?? {} })));
  } catch (err) {
    response = { ok: false, error: String(err?.message ?? err) };
  }
  process.send({ type: 'result', id: msg.id, response });
});
