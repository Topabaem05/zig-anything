#!/bin/sh
# End-to-end check of unit mode for Python.
# Usage: tests/e2e_unit_python.sh <zig-anything>   (needs zig on PATH or $ZIG)
set -eu
ZA=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
ROOT=$(pwd)
PY=${PYTHON:-python3}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"

expect_fail() { if "$@" >"$WORK/out.txt" 2>&1; then cat "$WORK/out.txt"; echo "expected failure: $*" >&2; exit 1; fi; }

echo "== colorsys (copied from this Python's standard library)"
cp "$($PY -c 'import colorsys; print(colorsys.__file__)')" colorsys.py
cp colorsys.py colorsys.orig
"$ZA" bridge colorsys.py >/dev/null
"$ZA" record colorsys
echo "-- the stub port must fail"
expect_fail "$ZA" diff colorsys
grep -q NotImplementedError "$WORK/out.txt"
echo "-- the real port must match"
cp "$ROOT/tests/fixtures/colorsys/port.zig" zig/colorsys/src/port.zig
"$ZA" diff colorsys
echo "-- recording is deterministic"
cp zig-anything/units/colorsys/cases.jsonl cases1.jsonl
"$ZA" record colorsys >/dev/null
cmp cases1.jsonl zig-anything/units/colorsys/cases.jsonl
echo "-- enable routes callers to the port"
"$ZA" enable colorsys
test "$($PY -c 'import colorsys; print(colorsys.rgb_to_hsv(0.2, 0.4, 0.4))')" = "(0.5, 0.5, 0.4)"
if ZIG_ANYTHING_STRICT=1 ZIG_ANYTHING_LIB_COLORSYS=/nonexistent.so $PY -c 'import colorsys; colorsys.rgb_to_hsv(0.1, 0.2, 0.3)' 2>/dev/null; then
  echo "enabled module did not use the port" >&2; exit 1
fi
ZIG_ANYTHING_LIB_COLORSYS=/nonexistent.so $PY -c 'import colorsys; colorsys.rgb_to_hsv(0.1, 0.2, 0.3)'
"$ZA" diff colorsys --no-build >/dev/null
"$ZA" disable colorsys
cmp colorsys.py colorsys.orig

echo "== textkit (typed: str, list, dict, errors)"
cp "$ROOT/tests/fixtures/textkit/textkit.py" .
"$ZA" bridge textkit.py >/dev/null
"$ZA" record textkit
cp "$ROOT/tests/fixtures/textkit/port.zig" zig/textkit/src/port.zig
"$ZA" diff textkit
echo "-- mutation: naive summation must be caught in mean() only"
grep -v 'total += c;' "$ROOT/tests/fixtures/textkit/port.zig" > zig/textkit/src/port.zig
expect_fail "$ZA" diff textkit --json
$PY - "$WORK/out.txt" <<'PYEOF'
import json, sys
r = json.loads(open(sys.argv[1]).read().splitlines()[-1])
bad = sorted({m["func"] for m in r["mismatches"]})
assert bad == ["mean"], bad
print("mutation caught in", bad)
PYEOF
echo "e2e unit python OK"
