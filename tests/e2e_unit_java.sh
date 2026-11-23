#!/bin/sh
# End-to-end check of unit mode for Java (JNI shim over za_call).
# Usage: tests/e2e_unit_java.sh <zig-anything>   (needs a JDK 21+, python3 and zig)
set -eu
ZA=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
ROOT=$(pwd)
PY=${PYTHON:-python3}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"
expect_fail() { if "$@" >"$WORK/out.txt" 2>&1; then cat "$WORK/out.txt"; echo "expected failure: $*" >&2; exit 1; fi; }

cp "$ROOT/tests/fixtures/jkit/TextOps.java" .
"$ZA" bridge TextOps.java
"$ZA" record textops
grep -q '"type":"ArithmeticException"' zig-anything/units/textops/cases.jsonl
expect_fail "$ZA" diff textops
cp "$ROOT/tests/fixtures/jkit/port.zig" zig/textops/src/port.zig
"$ZA" diff textops
"$ZA" gate textops
echo "-- bench and tune measure the Java port (za_call_id path)"
"$ZA" bench textops --min-ms 20
grep -q '"port_native_allocs"' zig-anything/units/textops/bench.json
grep -q '"original_host_bytes"' zig-anything/units/textops/bench.json
grep -q 'FAST = checkIds()' zig/textops/java/zigport/ZigPort.java
"$ZA" tune textops --optimize ReleaseSafe --cpu baseline --allocator smp --min-ms 5 --repeat 1 >tune.txt
grep -q "best for speed" tune.txt

echo "-- a Java caller uses the generated wrapper"
mkdir -p caller
cat > caller/Caller.java <<'JEOF'
import zigport.ZigPort;

public class Caller {
    public static void main(String[] args) {
        System.out.print(ZigPort.floorMod(-7, 3) + " " + java.util.Arrays.toString(ZigPort.cumsum(new int[] {Integer.MAX_VALUE, 1})) + " " + ZigPort.countWords("  a\tb  "));
        try {
            ZigPort.floorMod(1, 0);
        } catch (ArithmeticException e) {
            System.out.print(" ArithmeticException");
        }
        System.out.println(" fast=" + ZigPort.zaFastPath());
    }
}
JEOF
javac -nowarn -d caller/classes caller/Caller.java zig/textops/java/zigport/ZigPort.java zig/textops/java/zigport/ZaJson.java
test "$(java -cp caller/classes Caller 2>/dev/null)" = "2 [2147483647, -2147483648] 2 ArithmeticException fast=true"

echo "-- mutation: truncating remainder is caught in floorMod only"
sed 's/return @mod(a, b);/return @rem(a, b);/' "$ROOT/tests/fixtures/jkit/port.zig" > zig/textops/src/port.zig
expect_fail "$ZA" diff textops --json
$PY - "$WORK/out.txt" <<'PYEOF'
import json, sys
lines = [l for l in open(sys.argv[1]).read().split("\n") if l.startswith("{")]
r = json.loads(lines[-1])
bad = sorted({m["func"] for m in r["mismatches"]})
assert bad == ["floorMod"], bad
print("mutation caught in", bad)
PYEOF
echo "e2e unit java OK"
