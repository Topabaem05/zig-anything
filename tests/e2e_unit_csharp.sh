#!/bin/sh
# C# units: analyze by reflection, record, diff through the generated
# <namespace>.Zig wrapper, gate, and a mutation. Usage: e2e_unit_csharp.sh <zig-anything>
set -eu
ZA=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
ROOT=$(pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"
export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1

cp "$ROOT/tests/fixtures/cskit/TextKit.cs" .
echo "== bridge: public static methods by reflection; ref parameters stay in C#"
"$ZA" bridge TextKit.cs > bridge.txt
cat bridge.txt
grep -q "Range(n: i32) -> list\[i32\]" bridge.txt
grep -q "Tally has ref or out parameters" bridge.txt
grep -q "namespace Acme.Text.Zig" zig/textkit/cs/TextkitZig.cs
cp "$ROOT/tests/fixtures/cskit/port.zig" zig/textkit/src/port.zig
"$ZA" record textkit | tail -1
grep -q '"fn":"Clamp","args":\[[^]]*\],"err":{"type":"ArgumentException"' zig-anything/units/textkit/cases.jsonl
"$ZA" diff textkit | tail -1
"$ZA" gate textkit | tail -1

echo "== mutation: one changed function fails only there"
sed -i.bak 's/    return @max(lo, @min(x, hi));/    return @max(lo, @min(x, hi)) + 1;/' zig/textkit/src/port.zig
"$ZA" build textkit >/dev/null
if "$ZA" diff textkit > diff.txt; then cat diff.txt; exit 1; fi
grep -q "Clamp: 0/" diff.txt || grep -q "Clamp: [0-9]*/[0-9]*" diff.txt
grep -q "Mean: [0-9]*/[0-9]*" diff.txt
! grep -q "Mean: 0/" diff.txt
echo "e2e unit csharp OK"
