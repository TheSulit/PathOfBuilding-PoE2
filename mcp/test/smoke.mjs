// Smoke test: run after every merge from upstream (npm test).
// Checks that the PoB internals the bridge relies on still behave as expected.
import assert from 'node:assert/strict';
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
  const before = await step('stats', 'get_stats', { keys: ['Life', 'TotalDPS'] }, (r) => assert.ok(r.sidebar.length > 5));
  const saved = await step('export code', 'save_build', {}, (r) => assert.ok(r.code.length > 100));
  await step('reload code', 'load_build', { code: saved.code }, (r) => assert.equal(r.class, 'Witch'));
  await step('round trip stats', 'get_stats', { keys: ['Life', 'TotalDPS'] },
    (r) => assert.deepEqual(r.values, before.values));
  await step('eval lua', 'eval_lua', { code: 'return build.characterLevel' }, (r) => assert.equal(r.results[0], 90));
} finally {
  pob.stop();
}

console.log(results.join('\n'));
const failed = results.filter((r) => r.startsWith('FAIL')).length;
console.log(failed ? `\n${failed} check(s) failed` : '\nall checks passed');
process.exit(failed ? 1 : 0);
