// Smoke test: run after every merge from upstream (npm test).
// Checks that the PoB internals the bridge relies on still behave as expected.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { PoB } from '../src/pob.js';

const pob = new PoB();
const results = [];
async function step(name, cmd, params, check) {
  const res = await pob.call(cmd, params);
  try {
    assert.ok(res.ok, res.error);
    if (check) check(res.result);
    results.push(`ok   ${name}`);
  } catch (e) {
    results.push(`FAIL ${name}: ${e.message}`);
  }
  return res.result;
}

try {
  await pob.start();
  await step('new build', 'new_build', {}, (r) => assert.ok(r.class));
  await step('set class', 'set_class', { class: 'Witch', ascendancy: 'Infernalist' },
    (r) => assert.equal(r.ascendancy, 'Infernalist'));
  await step('set level', 'set_level', { level: 90 }, (r) => assert.ok(r.changes.Life.after > r.changes.Life.before));
  await step('add skill', 'add_skill_group', { gems: ['Fireball'], set_main: true },
    (r) => assert.ok(r.changes.TotalDPS.after > 0));
  const nodes = await step('search nodes', 'search_nodes', { query: 'fire', type: 'Notable', limit: 1 },
    (r) => assert.ok(r.nodes.length === 1));
  await step('alloc node', 'alloc_nodes', { nodes: [nodes.nodes[0].id] }, (r) => assert.equal(r.failed.length, 0));
  const base = await step('search base', 'search_item_bases', { query: 'circlet', type: 'Helmet', limit: 1 },
    (r) => assert.ok(r.bases.length === 1));
  await step('add item', 'add_item', { text: `Rarity: RARE\nTest Crown\n${base.bases[0].name}\n+80 to maximum Life` },
    (r) => assert.equal(r.item.slot, 'Helmet'));
  await step('config', 'set_config', { values: { enemyFireResist: 90 } }, (r) => assert.ok(r.changes.TotalDPS));
  await step('what if', 'what_if', { mods: '100% increased Fire Damage' }, (r) => assert.ok(r.changes.TotalDPS.after > r.changes.TotalDPS.before));
  await step('custom mods', 'set_custom_mods', { text: '+50 to maximum Life' }, (r) => assert.ok(r.changes.Life.after > r.changes.Life.before));
  await step('clear custom mods', 'set_custom_mods', { text: '' }, (r) => assert.ok(r.changes.Life.after < r.changes.Life.before));
  const before = await step('stats', 'get_stats', { keys: ['Life', 'TotalDPS'] }, (r) => assert.ok(r.sidebar.length > 5));
  const saved = await step('export code', 'save_build', {}, (r) => assert.ok(r.code.length > 100));
  await step('reload code', 'load_build', { code: saved.code }, (r) => assert.equal(r.class, 'Witch'));
  await step('round trip stats', 'get_stats', { keys: ['Life', 'TotalDPS'] },
    (r) => assert.deepEqual(r.values, before.values));
  await step('eval lua', 'eval_lua', { code: 'return build.characterLevel' }, (r) => assert.equal(r.results[0], 90));
  await step('what if stats', 'what_if', { mods: '+50 to maximum Life', stats: ['Life', 'TotalDPS', 'NoSuchStat'] }, (r) => {
    assert.ok(r.changes.Life.diff > 0);
    assert.equal(r.changes.TotalDPS.diff, 0);
    assert.deepEqual(r.unknownStats, ['NoSuchStat']);
  });
  await step('compare item', 'compare_item', { text: `Rarity: RARE\nTest Crown\n${base.bases[0].name}\n+120 to maximum Life`, stats: ['Life'] },
    (r) => assert.ok(r.slots[0].slot === 'Helmet' && r.slots[0].changes.Life.diff > 0));
  await step('search gems', 'search_gems', { query: 'fireball' }, (r) => assert.ok(r.gems.some((g) => g.name === 'Fireball')));
  await step('snapshot', 'snapshot_build', { name: 't' }, (r) => assert.equal(r.snapshots.length, 1));
  await step('change after snapshot', 'set_level', { level: 50 });
  await step('restore snapshot', 'restore_snapshot', { name: 't' }, (r) => assert.equal(r.level, 90));
  await step('jewel sockets', 'list_jewel_sockets', { include_unallocated: true, limit: 1 }, (r) => assert.ok(r.total > 0));
  // Ascendancy nodes are always global, so take a main tree node
  const wsNodes = await step('search node for weapon set', 'search_nodes', { query: 'damage', type: 'Normal', unallocated_only: true, limit: 20 });
  const wsNode = wsNodes.nodes.find((n) => !n.ascendancy);
  await step('weapon set alloc', 'alloc_nodes', { nodes: [wsNode.id], weapon_set: 1 },
    (r) => assert.equal(r.allocated[0]?.weaponSet, 1));
  await step('weapon set points', 'get_build_info', {}, (r) => assert.ok(r.weaponSetPointsUsed[0] > 0));

  // Loading another build must never write the previous build back into its file (dev mode auto-save)
  const tmpFile = path.join(os.tmpdir(), `pob-mcp-smoke-${process.pid}.xml`).replaceAll('\\', '/');
  await step('save temp build', 'save_build', { path: tmpFile });
  const original = fs.readFileSync(tmpFile, 'utf8');
  await step('load temp build', 'load_build', { path: tmpFile });
  await step('change temp build', 'set_level', { level: 10 });
  await step('switch build', 'new_build', {});
  results.push(fs.readFileSync(tmpFile, 'utf8') === original ? 'ok   no auto-save on build switch' : 'FAIL no auto-save on build switch: file was overwritten');
  fs.rmSync(tmpFile, { force: true });
} finally {
  pob.stop();
}

console.log(results.join('\n'));
const failed = results.filter((r) => r.startsWith('FAIL')).length;
console.log(failed ? `\n${failed} check(s) failed` : '\nall checks passed');
process.exit(failed ? 1 : 0);
