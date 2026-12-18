# Übergabe: PoB-MCP – Stand und Kontext für die nächste Session

Stand: 2026-12-18. Diese Datei fasst zusammen, was gebaut wurde, warum es so gebaut ist, was schon
geprüft ist und was noch offen ist. Die Nutzer-Doku steht in [README.md](README.md).
Wie wir Items auf dem Trade-Markt suchen und in PoB bewerten (Trade-API, Rate-Limit, Stat-IDs, Lua-Vorlage,
Besonderheiten von Svens Build Mea): [ITEM_SEARCH.md](ITEM_SEARCH.md). Vor jeder Item-Empfehlung lesen.

## Ziel des Projekts

Sven nutzt Path of Building (PoE2) und hat das Original geforkt. Claude soll über einen MCP-Server
**alle Werte eines Builds setzen, ändern und auslesen** können. Dabei muss der Fork **weiter Updates
vom Original übernehmen können**.

## Repo und Branches

| | |
|---|---|
| Lokaler Ordner | `C:\Users\Sven\Projects\PathOfBuilding-PoE2` |
| Fork (`origin`) | https://github.com/TheSulit/PathOfBuilding-PoE2 |
| Original (`upstream`) | https://github.com/PathOfBuildingCommunity/PathOfBuilding-PoE2 |
| `dev` | unveränderter Spiegel von `upstream/dev`, hier nie committen |
| `mcp` | Arbeitsbranch mit der Erweiterung (gepusht, trackt `origin/mcp`) |

Git-Identität ist **nur in diesem Repo** gesetzt: `TheSulit` mit GitHub-noreply-Adresse.

**Grundregel:** Nichts außerhalb von `mcp/` ändern. **Ausnahmen** (beide von Sven am 2026-12-18 gewollt):
1. Der Hook-Block am Ende von `launch:OnInit` in `src/Launch.lua` (Live-Anbindung).
2. Der unveränderte Commit aus dem offenen Original-PR PathOfBuildingCommunity/PathOfBuilding-PoE2#2866
   (1.0-Quest-Belohnungen: `src/Data/QuestRewards.lua`, `src/Classes/ImportTab.lua`, `spec/System/TestImportTab_spec.lua`),
   per Cherry-Pick als `e7d572a05`. Wird #2866 im Original gemergt, geht `update-from-upstream.ps1` sauber durch
   (gleicher Inhalt). Wird er dort geändert, die Version aus dem Original nehmen.

`git diff dev..mcp -- . ':!mcp'` zeigt genau diese Änderungen und sonst nichts.

**Projektregeln aus `AGENTS.md` (vom Original):** Nie selbst Pull Requests erstellen und keine
PR-Titel oder -Texte schreiben. Das gilt fürs Original. Für Svens eigenen Fork-Branch pushen wir direkt.

## Architektur

```
Claude ──MCP stdio──> mcp/src/server.js      (McpServer, 43 Tools, zod-Schemas)
                        └─ mcp/src/pob.js     (forkt Worker, IPC, Neustart bei Absturz)
                             └─ mcp/src/worker.js  (chdir src/, lädt Lua, ruft pob_call)
                                  └─ mcp/src/lua.js  (koffi-FFI auf runtime/lua51.dll = PoBs LuaJIT 2.1)
                                       └─ mcp/bridge/bridge.lua  (Befehle, JSON via dkjson)
                                            ├─ src/HeadlessWrapper.lua (Original, unverändert)
                                            └─ mcp/bridge/zlib.lua (echtes Inflate/Deflate via FFI → runtime/zlib1.dll)
```

Warum so:
- **Kein LuaJIT-Exe und kein Compiler auf dem Rechner** (nur Node 24, Git for Windows; kein Python, kein gcc).
  Lösung: PoBs eigene `lua51.dll` per `koffi` direkt aus Node laden. Vorteil: exakt dieselbe Engine
  und dieselben nativen Module (`lua-utf8.dll`, `socket.dll` …) wie die PoB-App.
- **Worker als eigener Prozess:** LuaJIT/PoB schreibt teils direkt auf C-stdout. Das würde den
  MCP-stdio-Kanal kaputt machen. Deshalb laufen Aufrufe über Node-IPC, und PoB-Ausgaben gehen nach stderr.
- Boot dauert ca. **3,5 s** (Baumdaten, Uniques). Der Worker startet beim Serverstart im Hintergrund.

## Stolpersteine, die schon gelöst sind

- `koffi` braucht ein Install-Skript. npm blockt es standardmäßig, deshalb einmalig
  `npm install-scripts approve koffi` (steht in `package.json`).
- `Modules/Main.lua` liest die globale Variable `arg` → in der Bridge auf `{}` gesetzt.
- `HeadlessWrapper` ruft bei Startfehlern `io.read()` auf und blockiert → `io.read` wird überschrieben.
- Die Headless-Stubs für `Inflate`/`Deflate` geben `""` zurück, damit gehen keine Build-Codes.
  `zlib.lua` ersetzt sie **nach** dem Laden von `HeadlessWrapper.lua` (vorher würden sie überschrieben).
- `print` geht nach stderr (Präfix `[pob]`).
- **Auto-Speichern im Dev-Modus:** Headless läuft PoB mit `launch.devMode`. `Build:Shutdown` speichert dann beim
  Build-Wechsel (`loadBuildFromXML`, `newBuild`) den alten Build in `build.dbFileName`. Weil `load_build` den Pfad setzt,
  wurde so am 2026-12-18 `Me.xml` mit einem Teststand überschrieben (danach repariert). Abhilfe: `main.disableDevAutoSave = true`
  in der Bridge. Der Smoke-Test prüft das ("no auto-save on build switch").
- Waffenset-Punkte: `spec.allocMode` (0 = normal, 1-3) vor `AllocNode` setzen und danach zurücksetzen. Ascendancy-Knoten,
  Keystones und Jewel-Sockel sind immer global. Welches Set gerechnet wird, bestimmt die Haupt-Skillgruppe
  (`SkillsTab:GetSocketGroupWeaponSet`), nicht allein das aktive Set.
- Item-Vergleich nutzt `build.calcsTab:GetMiscCalculator()` mit `{ repSlotName, repItem }`, wie der Item-Tooltip.
- Items immer mit `new("Item"):Item(text)` erzeugen; `new("Item", text)` wirft einen Fehler.
- Die Konfig-Variablenliste ist in `ConfigTab.lua` lokal → Zugriff über `require("Modules.ConfigOptions")`.
- `enemyIsBoss` hat standardmäßig **Pinnacle** (`defaultIndex = 3`). Ihn auf Pinnacle zu setzen ändert also nichts.
- Bei der Pinnacle-Voreinstellung bewirkt `enemyFireResist` 0 oder 50 kaum eine Änderung, 90 schon (Smoke-Test nutzt 90).
- `passivePointsUsed` zählt keine Ascendancy-Punkte, die stehen in `ascendancyPointsUsed`.
- `TreeTab:SetActiveSpec` wird bewusst nicht aufgerufen. `buildFlag = true` + `OnFrame` reicht zum Neuberechnen.
- Stats für `get_stats.sidebar` kommen aus `build.controls.statBox.list`. Das ist genau die PoB-Sidebar (Farbcodes entfernt).

## Live-Anbindung (seit 2026-12-18)

- `src/Launch.lua` lädt im Dev-Modus `../mcp/bridge/live.lua` (cwd ist `src/`). `live.lua` beendet sich sofort, wenn
  `__callbackTable__` existiert (HeadlessWrapper, busted-Tests).
- `live.lua`: TCP-Server auf 127.0.0.1:47913 (`POB_LIVE_PORT`), Zufalls-Token in `mcp/.live-token` (gitignored),
  eine Anfrage pro Frame über ein Wrapping von `launch.OnFrame`. Build-Wechsel werden sofort angewendet
  (Kopie der `newMode`-Schleife aus `main:OnFrame`), Neuberechnung = Kopie des `buildFlag`-Blocks aus `buildMode:OnFrame`.
  Wenn das Original diese Stellen umbaut, `live.lua` nachziehen.
- `live.lua` setzt `main.buildPath` auf `Dokumente/Path of Building (PoE2)/Builds/`, solange in den Optionen kein
  eigener Ordner gesetzt ist (Dev-Modus würde sonst `src/Builds` nehmen).
- `server.js`: Ziel `auto` (Standard, `POB_TARGET`), `app` oder `headless`; Tool `pob_target`. Antworten tragen `via`.
- **PoB im Hintergrund:** SimpleGraphic (`ui_main.cpp`, `ui_main_c::Frame`) ruft `OnFrame` nicht auf, solange das Fenster
  nicht aktiv ist und die Maus nicht darüber steht, außer eine Coroutine wartet (`coroutine._list` aus `Common.lua`).
  Ohne Gegenmaßnahme hingen alle Befehle, bis man ins PoB-Fenster klickt (am 2026-12-18 so passiert, auch ohne Minimieren).
  `live.lua` hält deshalb eine Coroutine dauerhaft pausiert und wartet im Hintergrund pro Frame per `socket.select`
  bis zu `BACKGROUND_WAIT` (0,5 s) auf seine Sockets. Vordergrund wird per LuaJIT-FFI (`GetForegroundWindow`) erkannt.
  Gemessen: Antwort im Hintergrund 6–23 ms, Leerlauf ca. 2,5 % eines Kerns (mit 0,1 s waren es ca. 12 %).
- Getestet: alle Befehle live gegen `Me.xml` in der Fork-App, Werte identisch zu headless; Sperre bei ungespeicherten
  Änderungen; Ende-zu-Ende über einen MCP-Client; Befehle bei PoB im Hintergrund; F5-Neustart (Port wird sofort wieder
  gebunden, `OnExit` schließt ihn vorher). Ein Neustart geht auch per `eval_lua` mit `launch.doRestart = "Restarting..."`
  (vorher `main.modes.BUILD.unsaved` prüfen). **Nicht getestet:** minimiertes Fenster, die busted-Suite nach der
  `Launch.lua`-Änderung.
- **Quest-Belohnungen beim Import:** `ImportTab:ImportQuestRewardConfig` setzt alle Quest-Optionen der Konfig aus den
  `quest_stats` des Accounts. Bei Svens 1.0-Charakter passt nichts davon zu `data.questRewards`, also löschte jeder
  Import seine Auswahl (Spirit fiel auf 1). `live.lua` wrappt die Funktion (sobald die Klasse geladen ist, in
  `patchImport`): Ist vorher etwas gewählt und danach nichts mehr, werden die alten Werte zurückgesetzt. Die
  gesendeten `quest_stats` landen jeweils in `mcp/.last-quest-stats.json` (gitignored), um später zu sehen, warum
  nichts passt. Getestet mit leeren Stats und mit einem echten Import (2026-12-18): alle 16 Quest-Optionen blieben,
  Spirit 100. Der Account schickte dabei nur `"59 [BrokenFace|Broken Boss Faces]"`, also gar keine Quest-Boni.
  Der eigentliche Fix (Import löscht nichts, wenn keine Quest-Boni kommen) gehört ins Original, nicht in den Fork.
- **1.0-Quest-Daten:** Mit #2866 (siehe Grundregel) sind die Interludes weg, neu sind Akt 5 „Waterwheel“ (Cisterns,
  5 % Life) und „Blighted Revulsion“ (Blighted Crypt, +40 Spirit). Akt 1–5 am 2026-12-18 gegen poe2db.tw/us/Quest
  (Tab „Quest Choice Passive“) geprüft: stimmt. Nicht in PoB: drei Expedition-Remnant-Boni laut poe2db (Vorana +5 %
  alle Element-Res, Uhtred +10 Spirit, Medved 5 % Life + 5 % Mana). Ob man einen oder alle bekommt, ist ungeklärt,
  darum nicht eingebaut. Die Weapon-Set-Punkte-Quests aus #2866 (Akt 4–6) sind nicht gegengeprüft.
  Die busted-Specs von #2866 liefen hier nicht (Docker aus); geprüft per frischem headless PoB.

## Bridge-Muster (für neue Befehle)

- Neuer Befehl = `function C.<name>(p) ... end` in `commands.lua` + `tool('<name>', ...)` in `server.js`.
- In Befehlen `host.*` statt PoB-Globals für Neuberechnen/Build-Wechsel nutzen (siehe Kopf von `commands.lua`).
- Ändernde Befehle in `mutate(function() ... return {..} end)` einpacken → automatisches Neuberechnen
  und `changes` (Werte vorher/nachher, Liste `KEY_STATS`).
- Fehler mit `error("...")` werfen. Die Meldung geht ohne Traceback zurück (mit `debug=true` im Parameter: mit Traceback).
- Pfade: `server.js` löst relative Pfade gegen den PoB-Builds-Ordner auf und hängt `.xml` an.

Wichtige PoB-Interna:
`build.spec` (`AllocNode`, `DeallocNode`, `SelectClass`, `SelectAscendClass`, `nodes`, `allocNodes`, `CountAllocNodes`),
`build.itemsTab` (`AddItem`, `slots[name]:SetSelItemId`, `PopulateSlots`, `DeleteItem`, `items`, `itemOrderList`),
`build.skillsTab` (`PasteSocketGroup(text)`, `socketGroupList`, `ProcessSocketGroup`), `build.mainSocketGroup`,
`build.configTab` (`input[var]`, `BuildModList`, `UpdateControls`), `build:SaveDB()`, `loadBuildFromXML()`, `newBuild()`,
`build.calcsTab.mainOutput`, `data.itemBasesByName`, `main.uniqueDB.list`.

## Svens Umgebung

- PoB-Builds-Ordner: `C:\Users\Sven\Documents\Path of Building (PoE2)\Builds` (enthält `Me.xml`:
  Warrior/Warbringer Lvl 92, Mortar Cannon/Cluster Grenade, Baumversion 0_5). Überschreibbar mit `POB_BUILDS_DIR`.
- Installierte PoB-App (separat vom Fork): `%APPDATA%\Path of Building Community (PoE2)`.
- MCP-Registrierung: Benutzer-Scope in `C:\Users\Sven\.claude.json` → `mcpServers["path-of-building"]`
  (`node C:/Users/Sven/Projects/PathOfBuilding-PoE2/mcp/src/server.js`).
  Backup der vorherigen Datei: `C:\Users\Sven\.claude.json.bak-before-pob-mcp`.
- Docker ist installiert. Die PoB-eigenen busted-Tests laufen über `docker compose run --rm busted-tests`
  (für die Bridge nicht nötig).

## Was verifiziert ist

- `npm test` (`mcp/test/smoke.mjs`): alle 31 Checks grün (Stand nach Ausbau am 2026-12-18). Abgedeckt sind Klasse, Level, Skill, Baumsuche + Allokation,
  Item-Basis-Suche + Item, Konfig, What-if, Stats, Build-Code-Export und Reimport mit identischen Werten, `eval_lua`.
- Über einen echten MCP-Client (stdio) alle 34 Tools gelistet. Mit `Me.xml` getestet: Laden, Stats, Konfig-Änderung
  mit DPS-Differenz, `list_items`, Speichern in den Builds-Ordner (Testdatei danach gelöscht).
- In der nächsten Session stehen die Tools als `mcp__path-of-building__*` bereit. In Claude selbst ist noch
  **kein Aufruf getestet**: als Erstes z. B. `list_saved_builds` → `load_build Me.xml` → `get_stats` ausprobieren.

## Offen / Ideen für später

- **Live-Anbindung an das offene PoB-Fenster** (Variante 2): Die Bridge arbeitet mit einer eigenen Instanz.
  Möglich wäre ein kleiner Socket-Hook in PoBs `OnFrame` (LuaSocket ist da). Das wäre aber eine Änderung in `src/`
  und damit eine kleine Konfliktstelle bei Updates. Nur machen, wenn Sven das will.
- Alternativ ohne `src/`-Änderung: Die gespeicherte Datei von PoB neu laden lassen (in der App manuell).
- Weitere mögliche Tools: Weapon-Sets/Loadouts wechseln (`build:SetActiveLoadout`), Jewels in Baum-Sockets,
  Gem-Suche (`skillsTab:FindSkillGem`), Item-Mods bearbeiten statt komplett ersetzen, Vergleich zweier Builds,
  Rechenaufschlüsselung (`build:GetSidebarBreakdown`).
- `Fire Infusion` wurde als unbekannter Gem gemeldet. `add_skill_group` gibt `unknownGems` zurück, eine
  Gem-Suchfunktion fehlt noch.
- Netzwerk (Charakter-Import von pathofexile.com, pobb.in) ist headless deaktiviert (`lcurl` wird übersprungen).

## Updates vom Original

```powershell
powershell -ExecutionPolicy Bypass -File C:\Users\Sven\Projects\PathOfBuilding-PoE2\mcp\update-from-upstream.ps1
```

Das Skript holt `upstream`, spult `dev` vor (nur Fast-Forward), merged `dev` → `mcp`, führt `npm install` und `npm test` aus
und pusht beide Branches. Wird der Test rot, hat das Original interne Lua-APIs geändert. Dann `bridge.lua` anpassen.
