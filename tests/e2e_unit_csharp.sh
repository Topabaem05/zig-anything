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
# The same cases with every call on JSON (no za_call_v).
ZIG_ANYTHING_TYPED=0 "$ZA" diff textkit | tail -1
"$ZA" gate textkit | tail -1

echo "== typed calls (za_call_v) and JSON calls give the same answers, edge cases included"
TFM=$(sed -n 's:.*<TargetFramework>\(.*\)</TargetFramework>.*:\1:p' zig-anything/units/textkit/csharp/za_driver.csproj)
mkdir -p caller
cat > caller/caller.csproj <<EOF
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>$TFM</TargetFramework>
    <Nullable>disable</Nullable>
    <ImplicitUsings>disable</ImplicitUsings>
    <EnableDefaultCompileItems>false</EnableDefaultCompileItems>
    <InvariantGlobalization>true</InvariantGlobalization>
  </PropertyGroup>
  <ItemGroup>
    <Compile Include="Program.cs" />
    <Compile Include="../zig/textkit/cs/TextkitZig.cs" />
  </ItemGroup>
</Project>
EOF
cat > caller/Program.cs <<'CSEOF'
using System;
using Acme.Text.Zig;

static class Program
{
    static void T(string name, Func<object> f)
    {
        try
        {
            var v = f();
            var s = v is System.Collections.IEnumerable e && !(v is string) ? "[" + string.Join(",", System.Linq.Enumerable.Cast<object>(e)) + "]" : Convert.ToString(v, System.Globalization.CultureInfo.InvariantCulture);
            Console.WriteLine(name + " " + s);
        }
        catch (Exception e) { Console.WriteLine(name + " " + e.GetType().Name + ": " + e.Message); }
    }

    static void Main()
    {
        T("clamp", () => TextKit.Clamp(5, 1, 10));
        T("clamp-big", () => TextKit.Clamp(long.MaxValue, long.MinValue, long.MaxValue));
        T("clamp-bad", () => TextKit.Clamp(1, 2, 0));
        T("mean", () => TextKit.Mean(new[] { 1.0, 2.0, 4.0 }));
        T("mean-empty", () => TextKit.Mean(new double[0]));
        T("mean-null", () => TextKit.Mean(null));
        T("mean-nan", () => TextKit.Mean(new[] { double.NaN }));
        T("mean-inf", () => TextKit.Mean(new[] { double.PositiveInfinity, 1 }));
        T("vowels", () => TextKit.CountVowels("H\u00e9llo w\u00f6rld AEIOU"));
        T("vowels-lone-surrogate", () => TextKit.CountVowels("a\ud800e"));
        T("vowels-null", () => TextKit.CountVowels(null));
        T("range", () => TextKit.Range(5));
        T("range-negative", () => TextKit.Range(-1));
        T("noop", () => { TextKit.Noop(3); return "done"; });
    }
}
CSEOF
dotnet build caller -c Release -nologo -v q -clp:ErrorsOnly >/dev/null
DLL=$(ls caller/bin/Release/*/caller.dll)
dotnet "$DLL" > typed.txt
ZIG_ANYTHING_TYPED=0 dotnet "$DLL" > json.txt
cat typed.txt
cmp typed.txt json.txt

echo "== mutation: one changed function fails only there"
sed -i.bak 's/    return @max(lo, @min(x, hi));/    return @max(lo, @min(x, hi)) + 1;/' zig/textkit/src/port.zig
"$ZA" build textkit >/dev/null
if "$ZA" diff textkit > diff.txt; then cat diff.txt; exit 1; fi
grep -q "Clamp: 0/" diff.txt || grep -q "Clamp: [0-9]*/[0-9]*" diff.txt
grep -q "Mean: [0-9]*/[0-9]*" diff.txt
! grep -q "Mean: 0/" diff.txt
echo "e2e unit csharp OK"
