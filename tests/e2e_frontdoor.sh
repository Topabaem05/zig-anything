#!/bin/sh
# End-to-end check of whole-app porting step by step: front door, wire, lift.
# Usage: tests/e2e_frontdoor.sh <zig-anything>   (needs zig and python3)
set -eu
ZA=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
ROOT=$(pwd)
ZIG=${ZIG:-zig}
PY=${PYTHON:-python3}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"
R="$ROOT/tests/fixtures/tcli"
cp "$R/python/tcli.py" .

"$ZA" app record --inputs "$R/inputs.jsonl" -- "$PY" tcli.py
"$ZA" app front-door -- "$PY" tcli.py
echo "-- 100% fallback still matches"
(cd zig/app && "$ZIG" build -Doptimize=ReleaseSafe)
"$ZA" app replay -- ./zig/app/zig-out/bin/app

echo "-- port two subcommands; lift must refuse while others fall back"
cp "$R/handlers.zig" zig/app/src/handlers.zig
sed 's/const bug = @import("tcli_options").bug;/const bug = false;/' "$R/zig/tcli.zig" > zig/app/src/tcli_impl.zig
"$ZA" app wire --commands upper len
if "$ZA" app lift > lift1.txt 2>&1; then cat lift1.txt; echo "lift should refuse" >&2; exit 1; fi
grep -q "still falling back: copy, div, now, frobnicate, _none, words" lift1.txt

echo "-- port the rest; lift succeeds and the lifted program matches alone"
"$ZA" app wire --commands div words copy now _none _default
"$ZA" app lift
test -x zig/app-lifted/zig-out/bin/app
"$ZA" app replay -- ./zig/app-lifted/zig-out/bin/app
grep -q "const original" zig/app-lifted/src/main.zig && { echo "lifted program still has the fallback" >&2; exit 1; }
echo "-- library front door: every unit's port in one Zig package"
mkdir -p "$WORK/lib" && cd "$WORK/lib"
printf 'def twice(x: int) -> int:\n    return 2 * x\n' > mathy.py
"$ZA" bridge mathy.py >/dev/null
printf 'const zart = @import("zart.zig");\npub fn twice(x: i64) !i64 {\n    return 2 * x;\n}\n' > zig/mathy/src/port.zig
"$ZA" app front-door --library --name lib | tail -1
grep -q 'pub const mathy = @import("mathy");' zig/lib/src/root.zig
echo "e2e front door OK"
