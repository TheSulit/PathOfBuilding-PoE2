# PoB MCP (Path of Building PoE2 für Claude)

Ein MCP-Server, mit dem Claude Path of Building (PoE2) direkt bedienen kann: Builds laden, Klasse, Level,
Passivbaum, Items, Skills und Konfiguration ändern, Werte auslesen, What-if-Rechnungen durchführen und
Builds speichern.

## Wie es funktioniert

```
Claude ──MCP (stdio)──> src/server.js ──IPC──> src/worker.js ──koffi──> runtime/lua51.dll (PoBs LuaJIT)
                                                                       └─ mcp/bridge/bridge.lua
                                                                          └─ src/HeadlessWrapper.lua (Original-PoB)
```

- PoB läuft **headless** (ohne Fenster) über die `HeadlessWrapper.lua` aus dem Original.
- Gerechnet wird mit **PoBs eigener LuaJIT-DLL** und den Original-Modulen, also exakt wie in der App.
- `bridge/bridge.lua` bietet PoBs interne Funktionen als Befehle an (`pob_call(json)`).
- `bridge/zlib.lua` ersetzt die leeren Inflate/Deflate-Stubs des Headless-Modus, damit Build-Codes funktionieren.
- Der Worker ist ein eigener Prozess: Wenn PoB abstürzt, startet ihn der Server beim nächsten Aufruf neu.

**Im Originalcode (`src/`, `runtime/`) wird nichts geändert.** Alles liegt in `mcp/`, damit Updates vom
Original konfliktfrei bleiben.

## Einrichtung

```powershell
cd mcp
npm install
npm test
```

In Claude registriert als `path-of-building` (Benutzer-Scope in `~/.claude.json`):

```json
"path-of-building": { "type": "stdio", "command": "node", "args": ["C:/Users/Sven/Projects/PathOfBuilding-PoE2/mcp/src/server.js"] }
```

Der Builds-Ordner ist standardmäßig `Dokumente\Path of Building (PoE2)\Builds`
(änderbar über die Umgebungsvariable `POB_BUILDS_DIR`). Builds, die Claude dort speichert, erscheinen direkt in der PoB-App.

## Tools

| Bereich | Tools |
|---|---|
| Builds | `list_saved_builds`, `new_build`, `load_build` (Datei / Code / XML), `save_build`, `get_build_info` |
| Werte | `get_stats` (Sidebar + rohe Output-Werte), `what_if` (Mods testen ohne Änderung) |
| Charakter/Baum | `set_level`, `list_classes`, `set_class`, `search_nodes`, `list_allocated_nodes`, `alloc_nodes`, `dealloc_nodes`, `import_tree_url`, `undo_tree` |
| Items | `list_items`, `get_item`, `search_item_bases`, `search_uniques`, `add_item`, `add_unique`, `equip_item`, `unequip_slot`, `remove_item` |
| Skills | `list_skills`, `add_skill_group`, `update_skill_group`, `remove_skill_group`, `set_main_skill` |
| Konfiguration | `list_config`, `set_config`, `set_custom_mods` |
| Alles andere | `eval_lua`: beliebiges Lua innerhalb von PoB (`build`, `data`, `main`) |

Jede Änderung liefert `changes` zurück, also die wichtigsten Werte vorher und nachher
(DPS, Life, ES, Resistenzen, EHP usw.).

## Updates vom Original

Branches: `dev` ist ein unveränderter Spiegel des Originals, `mcp` enthält diese Erweiterung.

```powershell
powershell -ExecutionPolicy Bypass -File mcp\update-from-upstream.ps1
```

Das Skript holt `upstream/dev`, spult `dev` vor, merged in `mcp`, führt `npm test` aus und pusht.
Wenn der Smoke-Test nach einem Update fehlschlägt, hat das Original interne Lua-APIs umgebaut.
Dann muss nur `bridge/bridge.lua` angepasst werden.

## Grenzen

- Die Bridge arbeitet mit einer eigenen PoB-Instanz und nicht mit dem offenen PoB-Fenster.
  Zum Ansehen den Build speichern und in PoB öffnen (oder neu laden).
- Netzwerkfunktionen (Charakter-Import von pathofexile.com, pobb.in) sind headless deaktiviert.
  Build-Codes funktionieren aber.
