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
echo "e2e unit c OK"
