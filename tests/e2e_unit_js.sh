#!/bin/sh
# End-to-end check of unit mode for TypeScript/JavaScript (Zig port in wasm32).
# Usage: tests/e2e_unit_js.sh <zig-anything>   (needs node >= 22.6 and zig)
set -eu
ZA=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
ROOT=$(pwd)
PY=${PYTHON:-python3}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"
expect_fail() { if "$@" >"$WORK/out.txt" 2>&1; then cat "$WORK/out.txt"; echo "expected failure: $*" >&2; exit 1; fi; }

cp "$ROOT/tests/fixtures/jskit/jskit.ts" .
cp jskit.ts jskit.orig
"$ZA" bridge jskit.ts >/dev/null
"$ZA" record jskit
expect_fail "$ZA" diff jskit
cp "$ROOT/tests/fixtures/jskit/port.zig" zig/jskit/src/port.zig
"$ZA" diff jskit
test -f zig/jskit/zig-out/bin/za_jskit.wasm

echo "-- package: an npm package with the wasm module"
"$ZA" package jskit
test "$(cd / && node -e "import('$WORK/dist/jskit-zig/index.mjs').then(m => console.log(Object.is(m.safeDiv(-1, 2), -0), m.utf16Length('a\u{1F600}')))")" = "true 3"
echo "-- enable: importers get the port"
"$ZA" enable jskit
printf 'import { safeDiv, utf16Length } from "./jskit.ts";\nconsole.log(Object.is(safeDiv(-1, 2), -0), utf16Length("a\\u{1F600}"));\n' > use.mjs
test "$(node use.mjs)" = "true 3"
if ZIG_ANYTHING_STRICT=1 ZIG_ANYTHING_LIB_JSKIT=/nonexistent.wasm node use.mjs >/dev/null 2>&1; then
  echo "enabled module did not use the port" >&2; exit 1
fi
test "$(ZIG_ANYTHING_LIB_JSKIT=/nonexistent.wasm node use.mjs)" = "true 3"
"$ZA" disable jskit
cmp jskit.ts jskit.orig

echo "-- mutation: counting code points instead of UTF-16 units is caught in utf16Length only"
sed 's/n += if (len == 4) 2 else 1;/n += 1;/' "$ROOT/tests/fixtures/jskit/port.zig" > zig/jskit/src/port.zig
expect_fail "$ZA" diff jskit --json
$PY - "$WORK/out.txt" <<'PYEOF'
import json, sys
r = json.loads(open(sys.argv[1]).read().rstrip("\n").split("\n")[-1])
bad = sorted({m["func"] for m in r["mismatches"]})
assert bad == ["utf16Length"], bad
print("mutation caught in", bad)
PYEOF
echo "e2e unit js OK"
