#!/bin/sh
# End-to-end check of unit mode for C.
# Usage: tests/e2e_unit_c.sh <zig-anything>   (needs zig on PATH or $ZIG)
set -eu
ZA=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
ROOT=$(pwd)
ZIG=${ZIG:-zig}
PY=${PYTHON:-python3}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"
expect_fail() { if "$@" >"$WORK/out.txt" 2>&1; then cat "$WORK/out.txt"; echo "expected failure: $*" >&2; exit 1; fi; }

cp "$ROOT/tests/fixtures/mathx/mathx.c" .
"$ZA" bridge mathx.c
"$ZA" record mathx
grep -q '"crash":"crash:SEGV"' zig-anything/units/mathx/cases.jsonl
echo "-- the stub port must fail"
expect_fail "$ZA" diff mathx
echo "-- the real port must match, crashes included"
cp "$ROOT/tests/fixtures/mathx/port.zig" zig/mathx/src/port.zig
"$ZA" diff mathx

echo "-- drop-in: the same program linked with the original and with the port"
cat > main.c <<'CEOF'
#include <stdio.h>
#include "zig/mathx/c/mathx_zig.h"
int main(void) {
    printf("%d %d %u %zu %.17g %d\n", floor_div(-7, 2), floor_div(7, 0), fnv1a("hello"),
           count_vowels("Programming in Zig"), lerp(1.0, 3.0, 0.25), is_pow2(1024));
    return 0;
}
CEOF
"$ZIG" cc -O2 -o with_c main.c mathx.c
"$ZIG" cc -O2 -o with_zig main.c -Lzig/mathx/zig-out/lib -lza_mathx -Wl,-rpath,"$WORK/zig/mathx/zig-out/lib"
./with_c > out_c.txt
./with_zig > out_zig.txt
cat out_zig.txt
cmp out_c.txt out_zig.txt

echo "-- mutation: truncating division must be caught in floor_div only"
sed 's/return @divFloor(a, b);/return @divTrunc(a, b);/' "$ROOT/tests/fixtures/mathx/port.zig" > zig/mathx/src/port.zig
expect_fail "$ZA" diff mathx --json
$PY - "$WORK/out.txt" <<'PYEOF'
import json, sys
r = json.loads(open(sys.argv[1]).read().rstrip("\n").split("\n")[-1])
bad = sorted({m["func"] for m in r["mismatches"]})
assert bad == ["floor_div"], bad
print("mutation caught in", bad)
PYEOF
echo "-- shadow: the original's symbols run both; the original is compiled renamed"
mkdir -p "$WORK/cshadow" && cd "$WORK/cshadow"
cp "$ROOT/tests/fixtures/mathx/mathx.c" .
"$ZA" bridge mathx.c >/dev/null
cp "$ROOT/tests/fixtures/mathx/port.zig" zig/mathx/src/port.zig
sed -i.bak 's/    return a + (b - a) \* t;/    return a + (b - a) * t + 1.0;/' zig/mathx/src/port.zig
"$ZA" build mathx >/dev/null
"$ZA" shadow mathx | tail -1
printf '#include <stdio.h>\nint floor_div(int a, int b);\ndouble lerp(double a, double b, double t);\nint uses_helper(int x);\nint main(void) { printf("%%d %%g %%d\\n", floor_div(-7, 2), lerp(0, 10, 0.5), uses_helper(4)); return 0; }\n' > caller.c
rm -f zig-anything/units/mathx/shadow.log
"$ZIG" cc -c mathx.c $(cat zig/mathx/c/mathx_shadow.flags) -o orig.o
"$ZIG" cc -c zig/mathx/c/mathx_shadow.c -o shadow.o
"$ZIG" cc caller.c orig.o shadow.o -o caller
test "$(./caller)" = "-4 5 4"
grep -q '"fn":"lerp","original":5,"port":6' zig-anything/units/mathx/shadow.log
test "$(wc -l < zig-anything/units/mathx/shadow.log | tr -d ' ')" = 1
cd "$WORK"
echo "e2e unit c OK"
