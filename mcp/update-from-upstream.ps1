# Holt Updates vom Original-PoB und fuehrt sie in den mcp-Branch zusammen.
#   powershell -ExecutionPolicy Bypass -File mcp\update-from-upstream.ps1
$ErrorActionPreference = 'Stop'
Set-Location (Join-Path $PSScriptRoot '..')

if (git status --porcelain) { throw 'Es gibt uncommittete Aenderungen. Erst committen oder stashen.' }

git fetch upstream
if ($LASTEXITCODE -ne 0) { throw 'git fetch upstream fehlgeschlagen' }

# dev = unveraenderter Spiegel des Originals
git switch dev
git merge --ff-only upstream/dev
if ($LASTEXITCODE -ne 0) { throw 'dev ist vom Original abgewichen; bitte manuell pruefen.' }
git push origin dev

# mcp = deine Erweiterung oben drauf
git switch mcp
git merge dev -m 'Merge upstream dev into mcp'
if ($LASTEXITCODE -ne 0) { throw 'Merge-Konflikt: bitte aufloesen (oder Claude fragen), dann npm test im mcp-Ordner. Einzige Stelle ausserhalb von mcp/: der Live-Hook-Block am Ende von launch:OnInit in src/Launch.lua.' }

Push-Location mcp
npm install --no-audit --no-fund
npm test
$testExit = $LASTEXITCODE
Pop-Location
if ($testExit -ne 0) { throw 'Smoke-Test fehlgeschlagen: die Bridge muss an die neue PoB-Version angepasst werden.' }

git push origin mcp
Write-Host 'Update fertig, Smoke-Test gruen.'
