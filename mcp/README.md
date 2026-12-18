# PoB MCP (Path of Building PoE2 für Claude)

Ein MCP-Server, mit dem Claude Path of Building (PoE2) direkt bedienen kann: Builds laden, Klasse, Level,
Passivbaum, Items, Skills und Konfiguration ändern, Werte auslesen, What-if-Rechnungen durchführen und
Builds speichern.

## Wie es funktioniert

Die Tools arbeiten entweder **live in der offenen PoB-App** oder in einem **PoB ohne Fenster** (headless).

```
                         ┌─ live (App aus dem Fork) ─ src/live.js ──TCP 127.0.0.1:47913──> bridge/live.lua (im PoB-Fenster)
Claude ──MCP (stdio)──> src/server.js                                                             └─ bridge/commands.lua
                         └─ headless ─ src/worker.js ──koffi──> runtime/lua51.dll ─> bridge/bridge.lua
                                                                                        └─ bridge/commands.lua
                                                                                        └─ src/HeadlessWrapper.lua
```

- `bridge/commands.lua` enthält alle Befehle. Beide Wege nutzen dieselben Befehle.
- Jede Antwort sagt mit `via`, wo gearbeitet wurde (`app` oder `headless`). Standard ist `auto`:
  die App, wenn sie mit Hook läuft, sonst headless. Umschalten mit dem Tool `pob_target`.

### Live in der PoB-App

1. PoB **aus dem Fork** starten: `runtime\Path{space}of{space}Building-PoE2.exe` (die installierte App hat keinen Hook).
2. Einen Build öffnen. Claude arbeitet dann genau auf diesem Build, Änderungen sind sofort im Fenster sichtbar.
3. Änderungen sind ungespeichert, bis du in PoB speicherst (oder Claude `save_build` aufruft).

Sicherheit:
- Der Hook lauscht nur auf `127.0.0.1` und verlangt ein Zufalls-Token, das PoB beim Start nach `mcp/.live-token` schreibt.
- `load_build`/`new_build` ersetzen keinen Build mit ungespeicherten Änderungen (außer mit `discard_unsaved=true`).
- Das Auto-Speichern des Dev-Modus ist abgeschaltet. Die Fork-App verhält sich beim Speichern wie die installierte.
- Die Fork-App nutzt denselben Builds-Ordner wie die installierte App (`Dokumente\Path of Building (PoE2)\Builds`),
  außer in den Optionen ist ein anderer eingestellt.
- Pro Frame wird ein Befehl ausgeführt. Das klappt auch, wenn PoB im Hintergrund liegt: Der Hook hält die Frames am
  Laufen und wartet dort bis zu 0,5 s pro Frame auf Anfragen (Leerlauf ca. 2,5 % eines Kerns). Kommst du zurück ins
  PoB-Fenster, reagiert es dadurch höchstens 0,5 s später. Minimiert ist noch nicht getestet.

- PoB läuft **headless** (ohne Fenster) über die `HeadlessWrapper.lua` aus dem Original.
- Gerechnet wird mit **PoBs eigener LuaJIT-DLL** und den Original-Modulen, also exakt wie in der App.
- `bridge/bridge.lua` bietet PoBs interne Funktionen als Befehle an (`pob_call(json)`).
- `bridge/zlib.lua` ersetzt die leeren Inflate/Deflate-Stubs des Headless-Modus, damit Build-Codes funktionieren.
- Der Worker ist ein eigener Prozess: Wenn PoB abstürzt, startet ihn der Server beim nächsten Aufruf neu.

**Im Originalcode gibt es genau eine Änderung:** ein kleiner Block am Ende von `launch:OnInit` in `src/Launch.lua`.
Er lädt `mcp/bridge/live.lua`, wenn PoB aus dem Repo läuft. Alles andere liegt in `mcp/`.
Bei Updates vom Original kann höchstens dieser Block einen Merge-Konflikt auslösen.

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
| Ziel | `pob_target` (App, headless oder auto) |
| Builds | `list_saved_builds`, `new_build`, `load_build` (Datei / Code / XML), `save_build`, `get_build_info` |
| Werte | `get_stats` (Sidebar + rohe Output-Werte), `what_if` (Mods testen ohne Änderung, Zielwerte frei wählbar über `stats`), `compare_item` (Item gegen Ausgerüstetes rechnen wie im PoB-Tooltip) |
| Charakter/Baum | `set_level`, `list_classes`, `set_class`, `search_nodes`, `list_allocated_nodes`, `alloc_nodes`, `dealloc_nodes`, `import_tree_url`, `undo_tree`, `set_active_weapon_set`, `list_jewel_sockets`; `alloc_nodes` mit `weapon_set` setzt Waffenset-Punkte |
| Items | `list_items`, `get_item`, `search_item_bases`, `search_uniques`, `add_item`, `add_unique`, `equip_item`, `unequip_slot`, `remove_item` |
| Skills | `search_gems`, `list_skills`, `add_skill_group`, `update_skill_group`, `remove_skill_group`, `set_main_skill` |
| Konfiguration | `list_config`, `set_config`, `set_custom_mods` |
| Sicherungspunkte | `snapshot_build`, `restore_snapshot`, `list_snapshots`, `delete_snapshot` (ganzer Build, nur im Speicher) |
| Alles andere | `eval_lua`: beliebiges Lua innerhalb von PoB (`build`, `data`, `main`) |

Dateien werden **nur** durch `save_build` geschrieben. PoBs Auto-Speichern beim Build-Wechsel (Dev-Modus) ist abgeschaltet.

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

- Live geht nur mit der PoB-App aus dem Fork, nicht mit der installierten.
- Im Headless-Modus arbeitet Claude in einer eigenen Instanz. Zum Ansehen den Build speichern und in PoB öffnen.
- Netzwerkfunktionen (Charakter-Import von pathofexile.com, pobb.in) sind headless deaktiviert.
  Build-Codes funktionieren aber.
