#!/bin/sh
# End-to-end check of unit mode for Kotlin (top-level functions, Java bridge).
# Usage: tests/e2e_unit_kotlin.sh <zig-anything>   (needs kotlinc, a JDK 21+, python3 and zig)
set -eu
ZA=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
ROOT=$(pwd)
PY=${PYTHON:-python3}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"
expect_fail() { if "$@" >"$WORK/out.txt" 2>&1; then cat "$WORK/out.txt"; echo "expected failure: $*" >&2; exit 1; fi; }

cp "$ROOT/tests/fixtures/ktkit/TextKit.kt" .
"$ZA" bridge TextKit.kt --name ktkit > bridge.txt
cat bridge.txt
grep -q "risk TextKit.kt:.*generic or extension function '<T> identity'" bridge.txt
grep -q '"module": "demo.kt.TextKitKt"' zig-anything/units/ktkit/unit.json
"$ZA" record ktkit
grep -q '"type":"ArithmeticException"' zig-anything/units/ktkit/cases.jsonl
grep -q '"type":"IllegalArgumentException"' zig-anything/units/ktkit/cases.jsonl
expect_fail "$ZA" diff ktkit
cp "$ROOT/tests/fixtures/ktkit/port.zig" zig/ktkit/src/port.zig
"$ZA" diff ktkit
"$ZA" gate ktkit
"$ZA" bench ktkit --min-ms 10
grep -q '"port_native_allocs"' zig-anything/units/ktkit/bench.json

echo "-- a Kotlin caller uses the generated wrapper"
mkdir -p caller
cat > caller/Caller.kt <<'KTEOF'
import zigport.ZigPort

fun main() {
    val parts = mutableListOf(
        ZigPort.floorMod(-7, 3).toString(),
        ZigPort.cumsum(intArrayOf(Int.MAX_VALUE, 1)).joinToString(","),
        ZigPort.countWords("  a\tb  ").toString(),
        ZigPort.repeatWord("ab", 3),
    )
    try { ZigPort.checkedAdd(Long.MAX_VALUE, 1) } catch (e: ArithmeticException) { parts.add("ArithmeticException:" + e.message) }
    try { ZigPort.clamp(1.0, 2.0, 1.0) } catch (e: IllegalArgumentException) { parts.add("IllegalArgumentException:" + e.message) }
    parts.add("fast=" + ZigPort.zaFastPath())
    println(parts.joinToString(" "))
}
KTEOF
CLASSES=zig-anything/units/ktkit/java/classes
if [ -n "${KOTLIN_HOME:-}" ]; then KOTLINC="$KOTLIN_HOME/bin/kotlinc"; else KOTLINC=$(command -v kotlinc); fi
STDLIB=$(dirname "$(dirname "$(readlink -f "$KOTLINC")")")/lib/kotlin-stdlib.jar
"$KOTLINC" -nowarn caller/Caller.kt -cp "$CLASSES" -d caller/out 2>/dev/null
test "$(java -cp "caller/out:$CLASSES:$STDLIB" CallerKt 2>/dev/null)" = "2 2147483647,-2147483648 2 ababab ArithmeticException:long overflow IllegalArgumentException:lo > hi fast=true"

echo "-- mutation: truncating remainder is caught in floorMod only"
sed 's/return @mod(a, b);/return @rem(a, b);/' "$ROOT/tests/fixtures/ktkit/port.zig" > zig/ktkit/src/port.zig
expect_fail "$ZA" diff ktkit --json
$PY - "$WORK/out.txt" <<'PYEOF'
import json, sys
r = json.loads(open(sys.argv[1]).read().rstrip("\n").split("\n")[-1])
bad = sorted({m["func"] for m in r["mismatches"]})
assert bad == ["floorMod"], bad
print("mutation caught in", bad)
PYEOF
echo "-- nullable and collection types: Int?, String?, List<T>, Map<String, T>"
mkdir coll && cd coll
cp "$ROOT/tests/fixtures/ktcoll/Coll.kt" .
"$ZA" bridge Coll.kt > bridge.txt
grep -q "lengths(m: dict\[str, str\]) -> dict\[str, i32\]" bridge.txt
grep -q "orZero(x: i32?) -> i32" bridge.txt
grep -q "firstOrNull(xs: list\[str\]) -> str?" bridge.txt
"$ZA" record coll
grep -q '{"fn":"greet","args":\[null\],"ok":"hello, nobody"}' zig-anything/units/coll/cases.jsonl
expect_fail "$ZA" diff coll
cp "$ROOT/tests/fixtures/ktcoll/port.zig" zig/coll/src/port.zig
"$ZA" diff coll
cd ..
echo "e2e unit kotlin OK"
