#!/usr/bin/env node
// MCP server for Path of Building (PoE2). Drives the open PoB app (live hook) or a headless PoB, and exposes build editing tools.
import { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { z } from 'zod';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { PoB } from './pob.js';
import { LivePoB } from './live.js';

const BUILDS_DIR = process.env.POB_BUILDS_DIR
  ?? path.join(os.homedir(), 'Documents', 'Path of Building (PoE2)', 'Builds');

const pob = new PoB();
pob.start().catch((e) => process.stderr.write(`PoB failed to start: ${e.message}\n`));
const live = new LivePoB();

// auto: the PoB app when it runs with the live hook, otherwise headless
let target = ['auto', 'app', 'headless'].includes(process.env.POB_TARGET) ? process.env.POB_TARGET : 'auto';

async function backend() {
  if (target !== 'headless' && await live.connect()) return { via: 'app', impl: live };
  if (target === 'app') {
    throw new Error('the PoB app is not reachable: start runtime/Path of Building-PoE2.exe from the fork (the installed app has no live hook)');
  }
  return { via: 'headless', impl: pob };
}

const server = new McpServer({ name: 'path-of-building-poe2', version: '0.1.0' }, {
  instructions: [
    'Path of Building (PoE2). Works on the build open in the PoB app when the app runs from the fork (live hook), otherwise on a headless PoB. Every result says which one (via: "app" or "headless"); pob_target switches.',
    'In the app, changes show up in the window immediately and are unsaved until the user or save_build saves them. load_build/new_build refuse to replace a build with unsaved changes unless discard_unsaved=true.',
    'One build is loaded at a time; every change recalculates it.',
    'Mutating tools return `changes`: key stats before/after (DPS, Life, ES, resistances, EHP ...).',
    'Typical flow: load_build (file from list_saved_builds, a build code, or new_build) -> inspect with get_build_info/get_stats/list_* -> change -> save_build.',
    'Saving into the PoB Builds folder (relative path like "My Build.xml") makes the build show up in the PoB app.',
    'Use search_nodes / search_item_bases / search_uniques / list_config to find valid names before changing things.',
    'eval_lua runs arbitrary Lua inside PoB (globals: build, data, main) for anything the other tools do not cover.',
  ].join('\n'),
});

function resolveBuildPath(p) {
  if (!p) return p;
  let full = path.isAbsolute(p) ? p : path.join(BUILDS_DIR, p);
  if (!full.toLowerCase().endsWith('.xml')) full += '.xml';
  return full.replaceAll('\\', '/');
}

async function run(cmd, params) {
  let via = target;
  try {
    const b = await backend();
    via = b.via;
    const res = await b.impl.call(cmd, params);
    if (!res.ok) return { isError: true, content: [{ type: 'text', text: `[${via}] ${res.error}` }] };
    const result = res.result && typeof res.result === 'object' && !Array.isArray(res.result)
      ? { via, ...res.result } : { via, result: res.result };
    return { content: [{ type: 'text', text: JSON.stringify(result, null, 1) }] };
  } catch (e) {
    return { isError: true, content: [{ type: 'text', text: `PoB error (${via}): ${e.message}` }] };
  }
}

function tool(name, description, shape, handler) {
  server.registerTool(name, { description, inputSchema: shape }, handler ?? ((args) => run(name, args)));
}

const nodeRef = z.union([z.number(), z.string()]);

// --- Builds -----------------------------------------------------------------
tool('list_saved_builds', `List .xml builds in the PoB builds folder (${BUILDS_DIR}).`, {
  subfolder: z.string().optional(),
}, async ({ subfolder }) => {
  const dir = subfolder ? path.join(BUILDS_DIR, subfolder) : BUILDS_DIR;
  const entries = await fs.readdir(dir, { withFileTypes: true }).catch(() => []);
  const list = entries
    .filter((e) => e.isDirectory() || e.name.endsWith('.xml'))
    .map((e) => (e.isDirectory() ? `${e.name}/` : e.name));
  return { content: [{ type: 'text', text: JSON.stringify({ folder: dir, entries: list }, null, 1) }] };
});
tool('pob_target', 'Show or choose where the tools work: "app" (the open PoB window, needs PoB started from the fork), "headless" (separate PoB in the background) or "auto" (app when reachable).', {
  target: z.enum(['auto', 'app', 'headless']).optional(),
}, async ({ target: t }) => {
  if (t) target = t;
  const appReachable = await live.connect();
  return { content: [{ type: 'text', text: JSON.stringify({ target, appReachable, using: target === 'headless' ? 'headless' : appReachable ? 'app' : target === 'app' ? 'none (app not reachable)' : 'headless' }, null, 1) }] };
});
const discardUnsaved = z.boolean().optional().describe('app only: replace the open build even if it has unsaved changes');
tool('new_build', 'Start a fresh empty build (level 1 Ranger, nothing allocated).', { discard_unsaved: discardUnsaved });
tool('load_build', 'Load a build from a file in the builds folder (relative or absolute path), a PoB build code, or raw XML.', {
  path: z.string().optional().describe('e.g. "My Build.xml" (relative to the PoB builds folder) or an absolute path'),
  code: z.string().optional().describe('PoB export / share code'),
  xml: z.string().optional(),
  name: z.string().optional(),
  discard_unsaved: discardUnsaved,
}, (a) => run('load_build', { ...a, path: resolveBuildPath(a.path) }));
tool('save_build', 'Get the build code of the current build, and optionally save it as XML (relative path = PoB builds folder, so it appears in the PoB app).', {
  path: z.string().optional(),
  include_xml: z.boolean().optional(),
}, (a) => run('save_build', { ...a, path: resolveBuildPath(a.path) }));
tool('get_build_info', 'Class, ascendancy, level, points spent, main skill.', {});

// --- Stats ------------------------------------------------------------------
tool('get_stats', 'Stats as shown in the PoB sidebar. Optionally raw calc output values by key, or all values (filterable).', {
  keys: z.array(z.string()).optional().describe('raw output keys, e.g. ["TotalDPS","Life","FireResist"]'),
  all: z.boolean().optional().describe('return all numeric/string output values'),
  filter: z.string().optional().describe('with all=true: only keys containing this text'),
  minion: z.boolean().optional(),
});
const statsParam = z.array(z.string()).optional()
  .describe('raw output keys to compare, e.g. ["FullDPS","TotalEHP","PhysicalMaxHitTaken"] (see get_stats all=true). Given keys are always reported; default: key stats that change');
tool('what_if', 'Calculate the effect of extra modifiers without changing the build (e.g. "20% increased Fire Damage").', {
  mods: z.string().describe('one modifier per line, PoB mod syntax as on items'),
  stats: statsParam,
});
tool('compare_item', 'Compare an item against what is equipped, without changing the build (same calculation as the PoB item tooltip). Without slot: every valid slot of the active weapon set.', {
  text: z.string().optional().describe('PoB/game item text'),
  id: z.number().int().optional().describe('an item already in the build'),
  unique: z.string().optional().describe('unique name from search_uniques'),
  slot: z.string().optional().describe('e.g. Ring 1, Weapon 1, Jewel 12345'),
  stats: statsParam,
});

// --- Character / tree ---------------------------------------------------------
tool('set_level', 'Set character level (1-100).', { level: z.number().int() });
tool('list_classes', 'All classes and their ascendancies.', {});
tool('set_class', 'Change class and/or ascendancy.', {
  class: z.string(),
  ascendancy: z.string().optional(),
  reset_tree: z.boolean().optional().describe('clear all allocated passives first'),
});
tool('search_nodes', 'Search passive tree nodes by name or stat text. Sorted by distance from the allocated tree (pathLength = points needed).', {
  query: z.string(),
  type: z.enum(['Normal', 'Notable', 'Keystone', 'Socket', 'Mastery']).optional(),
  unallocated_only: z.boolean().optional(),
  search_stats: z.boolean().optional(),
  limit: z.number().int().optional(),
});
tool('list_allocated_nodes', 'All allocated passive nodes.', { notables_only: z.boolean().optional() });
tool('alloc_nodes', 'Allocate passive nodes by id or exact name; the shortest path to each is allocated too.', {
  nodes: z.array(nodeRef),
  weapon_set: z.number().int().optional().describe('1/2/3: allocate as weapon set passives (only active with that weapon set); default normal'),
});
tool('dealloc_nodes', 'Deallocate passive nodes (and nodes that depend on them).', { nodes: z.array(nodeRef) });
tool('import_tree_url', 'Replace the passive tree from a tree URL.', { url: z.string() });
tool('undo_tree', 'Undo the last passive tree change.', {});
tool('set_active_weapon_set', 'Switch the active weapon set (decides which weapon set passives and weapons count). As in the PoB app, a main skill that is only enabled in one weapon set keeps the calculation on that set.', {
  set: z.number().int().describe('1, 2 (or 3 if the build has a third set)'),
});
tool('list_jewel_sockets', 'Passive tree jewel sockets: allocated ones with their jewel; optionally unallocated ones with pathLength. Equip jewels with add_item/equip_item and slot "Jewel <nodeId>".', {
  include_unallocated: z.boolean().optional(),
  limit: z.number().int().optional(),
});

// --- Items --------------------------------------------------------------------
tool('list_items', 'Items in the build and what is equipped in each slot.', {});
tool('get_item', 'Full item text of an item by id.', { id: z.number().int() });
tool('search_item_bases', 'Find valid item base types (needed for the 3rd line of rare item text).', {
  query: z.string(), type: z.string().optional().describe('e.g. Helmet, Ring, Body Armour, Wand'), limit: z.number().int().optional(),
});
tool('search_uniques', 'Search the unique item database.', {
  query: z.string(), type: z.string().optional(), search_mods: z.boolean().optional(),
  with_mods: z.boolean().optional(), limit: z.number().int().optional(),
});
tool('add_item', 'Add an item from PoB/game item text and equip it (to `slot`, or the first free valid slot; slot=false to only add).', {
  text: z.string().describe('e.g. "Rarity: RARE\\nDoom Crown\\nGold Circlet\\n+80 to maximum Life\\n+40% to Fire Resistance"'),
  slot: z.union([z.string(), z.literal(false)]).optional().describe('e.g. Helmet, Body Armour, Weapon 1, Ring 2'),
});
tool('add_unique', 'Add a unique from the database by name and equip it.', { name: z.string(), slot: z.string().optional() });
tool('equip_item', 'Equip an existing item (by id) in a slot.', { id: z.number().int(), slot: z.string() });
tool('unequip_slot', 'Empty a slot.', { slot: z.string() });
tool('remove_item', 'Delete an item from the build.', { id: z.number().int() });

// --- Skills -------------------------------------------------------------------
tool('list_skills', 'Skill groups (socket groups) with their gems; isMain marks the group used for the main stats.', {});
tool('add_skill_group', 'Add a skill group from gem names (or PoB skill text "Name level/quality  count" per line).', {
  gems: z.array(z.union([z.string(), z.object({
    name: z.string(), level: z.number().int().optional(), quality: z.number().int().optional(),
    enabled: z.boolean().optional(), count: z.number().optional(),
  })])).optional(),
  text: z.string().optional(),
  label: z.string().optional(),
  slot: z.string().optional(),
  set_main: z.boolean().optional(),
});
tool('update_skill_group', 'Change a skill group: enable/disable, gem levels/quality, make it the main skill.', {
  index: z.number().int(),
  enabled: z.boolean().optional(),
  label: z.string().optional(),
  slot: z.string().optional(),
  gems: z.array(z.object({
    name: z.string(), level: z.number().int().optional(), quality: z.number().int().optional(),
    enabled: z.boolean().optional(), count: z.number().optional(),
  })).optional(),
  set_main: z.boolean().optional(),
});
tool('search_gems', 'Search skill and support gems by name or tag (all words must match). Use to find exact gem names.', {
  query: z.string(),
  kind: z.enum(['skill', 'support']).optional(),
  search_description: z.boolean().optional(),
  with_description: z.boolean().optional(),
  limit: z.number().int().optional(),
});
tool('remove_skill_group', 'Remove a skill group by index.', { index: z.number().int() });
tool('set_main_skill', 'Choose which skill group (and active skill within it) drives the main stats.', {
  index: z.number().int(), active_skill: z.number().int().optional(),
});

// --- Configuration ------------------------------------------------------------
tool('list_config', 'Configuration options (enemy, buffs, conditions, charges ...). Without filter: only options that are set.', {
  filter: z.string().optional().describe('search in var name and label, e.g. "charge", "boss", "shock"'),
  all: z.boolean().optional(),
});
tool('set_config', 'Set configuration options by var name (from list_config). null resets to default.', {
  values: z.record(z.string(), z.union([z.boolean(), z.number(), z.string(), z.null()])),
});
tool('set_custom_mods', 'Replace the "Custom modifiers" config box (one mod per line).', { text: z.string() });

// --- Restore points -----------------------------------------------------------
tool('snapshot_build', 'Remember the whole current build (tree, items, skills, config) under a name, to try changes and go back. Kept in memory until the server restarts.', {
  name: z.string().optional().describe('default "default"; same name overwrites'),
});
tool('restore_snapshot', 'Restore a build remembered with snapshot_build.', { name: z.string().optional() });
tool('list_snapshots', 'Remembered build snapshots.', {});
tool('delete_snapshot', 'Forget a snapshot.', { name: z.string() });

// --- Escape hatch -------------------------------------------------------------
tool('eval_lua', 'Run Lua inside PoB with full access (build, data, main, build.calcsTab.mainOutput ...). Returns the returned values and stat changes.', {
  code: z.string().describe('e.g. "return build.spec.curClassName"'),
  recalc: z.boolean().optional(),
  depth: z.number().int().optional().describe('table depth to serialise (default 2)'),
});

process.on('exit', () => { pob.stop(); live.stop(); });
await server.connect(new StdioServerTransport());
