# Items suchen und bewerten (Erkenntnisse, Stand 2026-12-18)

Wie wir für Svens Builds Upgrades finden: Trade-API abfragen, jeden Treffer in PoB als Ersatz rechnen, nach DPS/EHP
pro Preis sortieren. Gilt für die Live-Anbindung (`via: "app"`), headless geht genauso.

## Grundregeln

- **Nie speichern.** Sven prüft im PoB-Fenster und speichert selbst. Vor echten Änderungen `snapshot_build`.
- Vergleiche **nie** live in den Build schreiben, sondern mit `GetMiscCalculator` rechnen (siehe Vorlage unten).
  Jede `eval_lua`, die Konfig oder Custom Mods temporär ändert, braucht `pcall` und ein garantiertes Zurücksetzen
  und gibt am Ende den DPS „zurueck“ aus. Sonst bleibt bei einem Fehler ein falscher Zustand im Live-Build (ist passiert).
- **Anforderungen vor jeder Kaufempfehlung prüfen**: Charakterlevel (Gem Level 20 braucht Charakterlevel 90, 19 → 84,
  18 → 78) und Attribute gegen den echten Charakter. Der PoB-Level kann vom Spiel abweichen, bei Sven nachfragen.
- Preise sind eine Momentaufnahme, das immer dazusagen.
- Nach jedem Neuimport prüfen, ob die Quest-Belohnungen in der Konfig gesetzt sind (Spirit 100 statt 1). Der Import
  löschte sie, seit 2026-12-18 hält der Live-Hook sie fest (siehe NEXT_SESSION.md, „Quest-Belohnungen beim Import“).

## PoE2 Trade-API

- Realm `poe2`, Liga aktuell **"Conquerors of Wraeclast"** (`GET /api/trade2/data/leagues`).
- Suche: `POST https://www.pathofexile.com/api/trade2/search/poe2/<Liga>` → `{ id, total, result[] }`.
  `result` enthält höchstens **100 IDs**. Mehr Treffer nur über Preis-Teilbereiche (`price.min`/`max`).
- Details: `GET /api/trade2/fetch/<bis zu 10 IDs>?query=<id>&realm=poe2`.
- Link für Sven: `https://www.pathofexile.com/trade2/search/poe2/<Liga URL-kodiert>/<id>`.
- Header: `Content-Type: application/json` und ein generischer `User-Agent`. Keine persönlichen Daten mitschicken.
- **Rate-Limit**: Nach ~6 Suchen plus ~30 Fetches in kurzer Zeit kam 429 mit `Retry-After: 241` (4 Minuten Sperre,
  jede Anfrage währenddessen verlängert sie). Darum: höchstens eine Suche pro Lauf, 4 s zwischen den Fetches, bei
  429 den `Retry-After`-Header lesen und abwarten, nicht wiederholen.
- **Anonym erlaubt** sind Stat-Gruppen `and` und `count` (z. B. „2 von 3 Flats“). `weight` und `sum` lehnt die API
  anonym ab („Query is too complex… Logging in will increase this limit“). Gewichtete Filter kann Sven eingeloggt
  selbst hinzufügen, wir beschreiben ihm dann die Schritte.
- Die Trade-**Webseite** liegt hinter Cloudflare, der eingebaute Browser bekommt 403. Die API per `fetch` aus Node geht.
- Nützliche Filter: `status: { option: 'securable' }` (Sofortkauf), `type_filters.category` (z. B. `accessory.ring`),
  `rarity: nonunique`, `req_filters.lvl.max`, `trade_filters.price { option: 'divine', max }`, `sort: { price: 'asc' }`.

### Stat-IDs

| Stat | ID |
|---|---|
| Adds # to # Cold Damage to Attacks | `explicit.stat_4067062424` |
| Adds # to # Lightning Damage to Attacks | `explicit.stat_1754445556` |
| Adds # to # Physical Damage to Attacks | `explicit.stat_3032590688` |
| Adds # to # Fire Damage to Attacks | `explicit.stat_1573130764` |
| +# to maximum Life | `explicit.stat_3299347043` |
| Life gesamt | `pseudo.pseudo_total_life` |
| Lightning Resistance | `explicit.stat_1671376347` |
| Blitz-Res gesamt | `pseudo.pseudo_total_lightning_resistance` |
| Chaos Resistance | `explicit.stat_2923486259` |
| Chaos-Res gesamt | `pseudo.pseudo_total_chaos_resistance` |
| Element-Res gesamt | `pseudo.pseudo_total_elemental_resistance` |
| Mana Regeneration Rate | `explicit.stat_789117908` |

Weitere IDs: `GET /api/trade2/data/stats` (groß, lokal speichern und durchsuchen). Bei Flat-Damage-Stats vergleicht
der Filterwert den **Durchschnitt** von min und max.

### Vorlage: Suche + Details holen (Node, im Scratchpad ablegen)

```js
import fs from 'node:fs';
const H = { 'Content-Type': 'application/json', 'User-Agent': 'Mozilla/5.0 (pob-mcp helper)' };
const LEAGUE = 'Conquerors%20of%20Wraeclast';
const q = { query: { status: { option: 'securable' }, stats: [
    { type: 'count', value: { min: 2 }, filters: [            // "2 von 3"
      { id: 'explicit.stat_3032590688', value: { min: 10 } },
      { id: 'explicit.stat_4067062424', value: { min: 20 } },
      { id: 'explicit.stat_1754445556', value: { min: 20 } } ] },
    { type: 'and', filters: [
      { id: 'pseudo.pseudo_total_life', value: { min: 70 } },
      { id: 'pseudo.pseudo_total_lightning_resistance', value: { min: 15 } } ] } ],
  filters: {
    type_filters: { filters: { category: { option: 'accessory.ring' }, rarity: { option: 'nonunique' } } },
    req_filters: { filters: { lvl: { max: 85 } } },
    trade_filters: { filters: { price: { option: 'divine', max: 8 } } } } },
  sort: { price: 'asc' } };
const s = await (await fetch(`https://www.pathofexile.com/api/trade2/search/poe2/${LEAGUE}`,
  { method: 'POST', headers: H, body: JSON.stringify(q) })).json();
if (s.error) { console.log(s.error); process.exit(1); }
console.log('total', s.total, 'id', s.id);
const clean = d => d.replace(/\[([^\]|]*\|)?([^\]]*)\]/g, '$2');   // [Tag|Text] -> Text
const out = [];
for (let i = 0; i < s.result.length; i += 10) {
  const res = await fetch(`https://www.pathofexile.com/api/trade2/fetch/${s.result.slice(i, i + 10).join(',')}?query=${s.id}&realm=poe2`, { headers: H });
  if (res.status !== 200) { console.log('status', res.status, res.headers.get('retry-after')); break; }
  for (const r of (await res.json()).result) {
    const imp = (r.item.implicitMods || []).map(clean);
    const ex = [...(r.item.explicitMods || []), ...(r.item.runeMods || []), ...(r.item.desecratedMods || [])].map(clean);
    out.push({ price: `${r.listing.price?.amount} ${r.listing.price?.currency}`, name: `${r.item.name} ${r.item.typeLine}`,
      text: ['Rarity: RARE', r.item.name, r.item.typeLine, 'Item Level: ' + r.item.ilvl, 'Implicits: ' + imp.length, ...imp, ...ex].join('\n'),
      mods: [...imp, ...ex].join(' / ') });
  }
  await new Promise(r => setTimeout(r, 4000));
}
fs.writeFileSync('items.json', JSON.stringify(out));
```

Achtung bei Itemtexten in Lua: Nie in `string.format` als Formatstring verwenden („24% i“ wird als Format gelesen).

## In PoB bewerten

Dateien aus dem Scratchpad in der App laufen lassen: `loadfile` + `setfenv(f, getfenv(1))` (ein einfaches `dofile`
hat das globale `build` nicht). Die Tabelle `items` aus `items.json` als Lua-Literal (`[==[ … ]==]`) davorschreiben.

```lua
local ct = build.configTab
local keys = {"customMods","conditionEnemyChilled","conditionEnemyShocked"}  -- alles, was temporär geändert wird
local saved = {} for _, k in ipairs(keys) do saved[k] = ct.input[k] end
local rows, r = {}, {}
local ok, err = pcall(function()
  -- build-spezifische Annahmen hier setzen (siehe "Build Mea")
  ct:BuildModList(); build.calcsTab:BuildOutput()
  local f = build.calcsTab:GetMiscCalculator()
  local b = f({})                                   -- Basis immer aus demselben Rechner, nicht mainOutput
  for _, x in ipairs(items) do
    local it = new("Item"):Item(x.text)
    local o = f({ repSlotName = "Ring 1", repItem = it })
    local unsup = {} for _, l in ipairs(it.explicitModLines) do if l.extra then unsup[#unsup+1] = l.line end end
    rows[#rows+1] = { d = o.TotalDPS / b.TotalDPS - 1, s = ("%+5.1f%% DPS | Life %+4.0f EHP %+5.0f | %s"):format(
      (o.TotalDPS / b.TotalDPS - 1) * 100, o.Life - b.Life, o.TotalEHP - b.TotalEHP, x.label)
      .. (#unsup > 0 and (" UNSUPPORTED: " .. table.concat(unsup, "; ")) or "") }
  end
end)
table.sort(rows, function(a, c) return a.d > c.d end)
for _, x in ipairs(rows) do r[#r+1] = x.s end
for _, k in ipairs(keys) do ct.input[k] = saved[k] end
ct:BuildModList(); build.calcsTab:BuildOutput()
r[#r+1] = ("ok=%s %s | zurueck: DPS %.0f"):format(tostring(ok), tostring(err), build.calcsTab.mainOutput.TotalDPS)
return table.concat(r, "\n")
```

Weitere Rechner-Overrides: `addNodes`/`removeNodes` (Schlüssel sind **Knoten-Objekte**, nicht IDs; für Passivbaum-
Vergleiche über `node.path` bzw. `node.depends`), `repSlotName`/`repItem` für Items. Einzelne Mods testen:
Grund-Item plus Zusatzzeile als neues Item ersetzen, oder temporär `ct.input.customMods` setzen.

Spalten, die immer mit ausgegeben werden sollten: Resistenzen (gecappt?), Chaos-Res, Mana-Regen, Life, EHP.
Fallen Resistenzen unter das Cap oder verschwindet Leech/Mana-Regen des alten Items, muss das in die Empfehlung.

## Wie man ein Upgrade findet

1. **Stat-Gewichte rechnen**: je +10 jedes Kandidaten-Stats per Custom Mod testen. Zeigt, was überhaupt zählt
   (bei Mea: Kälte ≈ Blitz ≈ Physical pro Punkt, Feuer deutlich schwächer, Penetration 0).
2. **Präfix/Suffix-Platz bedenken**: Ringe haben 3 Präfixe (Flats und Life sind Präfixe). Ein Stat, der pro Punkt
   gut ist, kann trotzdem verlieren, weil er niedriger rollt (Physical-Flat auf Ringen ~12–17 Schnitt gegen ~27–30
   Kälte) oder einen anderen Präfix verdrängt.
3. **Suche bauen** mit `and`/`count`, großzügig genug, dann alle Treffer in PoB rechnen. Referenz-Item (z. B. das
   günstigste gute) mitrechnen, damit Sven sieht, was der Aufpreis bringt.
4. **Seltenheit der Mods** über poe2db (`https://poe2db.tw/us/`): Die Gewichtstabellen rendern nur im Browser
   (eingebauter Browser, Panel `#ModifiersCalc`, per `innerText` lesen). Chance pro Exalt ≈ Gewicht des Mods /
   Summe der Gewichte aller noch möglichen Mods derselben Art (Präfix/Suffix, ohne vorhandene Gruppen).
   Beispiele: Köcher „+1 Projektil-Skills“ 500/29.752; Ring Chaos-Res 1.500 von ~79.000 Suffix-Gewicht (1,9 %).
5. **Kosten bei höherem Budget** prüfen: Mehr Budget bringt oft nichts (Ringe 5–8 Divine waren nicht besser als
   4 Divine, der Aufpreis kam von nutzlosen Mods wie überkappter Res oder Cast Speed).

## Build Mea (Ranger/Deadeye, Ice Shot, Windripper)

- PoB modelliert Windrippers „Penetrate infinite Cold/Lightning Resistance of Chilled/Shocked monsters“ nicht.
  Realistisch rechnen mit Custom Mods `Damage Penetrates 200% Cold Resistance` + `… Lightning Resistance` und
  `conditionEnemyChilled`/`conditionEnemyShocked` = true. Leopold's Applause (Penetration bis −50 %) ist dafür nötig.
  Realistischer DPS ist etwa das Dreifache der PoB-Anzeige.
- Ice Bite II bleibt (schnelles Freeze), auch wenn PoB 0 % Single Target zeigt. Fork ist der tauschbare Slot.
- Killer Instinct, Marked for Sickness, Deep Freeze, Frazzled zeigen 0 %, weil ihre Bedingung in der Konfig fehlt.
  Nicht als nutzlos werten (Full Life allein: +6,5 %).
- Ice Shot verbraucht ~159 Mana/s, Regeneration ~63/s. Items mit Mana-Regen nicht ersatzlos rauswerfen.
- Flache Evasion auf Schmuck ist viel wert (101 Evasion auf Demon Hold = ~518 Evasion im Bogen, ~700 EHP).
- Quest-Wahl: Charm-Dauer, Stun Threshold, 30 % Armour/Evasion/ES, alle Halls-Tests auf Resistenz,
  30 % Life Recovery from Flasks, dazu Akt 5 Waterwheel (5 % Life) und Blighted Revulsion (+40 Spirit).
