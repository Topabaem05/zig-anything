#!/bin/sh
# PowerShell units: analyze with the PowerShell parser, record, diff through
# the redeclared functions, gate, enable and a mutation. Usage: e2e_unit_powershell.sh <zig-anything>
set -eu
ZA=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
ROOT=$(pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"
export DOTNET_CLI_TELEMETRY_OPTOUT=1 POWERSHELL_TELEMETRY_OPTOUT=1

cp "$ROOT/tests/fixtures/pskit/pskit.ps1" .
echo "== bridge: param() types and [OutputType]; pipeline functions stay in PowerShell"
"$ZA" bridge pskit.ps1 > bridge.txt
cat bridge.txt
grep -q "Join-Words(Words: list\[str\], Sep: str) -> str" bridge.txt
grep -q "Measure-Stuff has begin/process blocks" bridge.txt
grep -q 'param(\[long\]$X, \[long\]$Lo = 0, \[long\]$Hi = 100)' zig/pskit/ps/pskit_zig.ps1
cp "$ROOT/tests/fixtures/pskit/port.zig" zig/pskit/src/port.zig
"$ZA" record pskit | tail -1
grep -q '"fn":"Get-Clamp","args":\[[^]]*\],"err":{"type":"ArgumentException"' zig-anything/units/pskit/cases.jsonl
"$ZA" diff pskit | tail -1
"$ZA" gate pskit | tail -1

echo "== enable: the original file dot-sources the wrapper; defaults and errors as before"
"$ZA" enable pskit | tail -1
out=$(pwsh -NoProfile -c '. ./pskit.ps1; Get-Clamp -X 500 -Hi 120; Join-Words @("a", "", "b") "+"; try { Get-Clamp 1 5 3 } catch { $_.Exception.GetType().Name }')
test "$out" = "120
a+b
ArgumentException"
"$ZA" disable pskit | tail -1

echo "== mutation: one changed function fails only there"
sed -i.bak 's/    return @max(Lo, @min(X, Hi));/    return @max(Lo, @min(X, Hi)) + 1;/' zig/pskit/src/port.zig
"$ZA" build pskit >/dev/null
if "$ZA" diff pskit > diff.txt; then cat diff.txt; exit 1; fi
grep -q "Join-Words: 197/197" diff.txt
echo "e2e unit powershell OK"
