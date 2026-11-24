#!/bin/sh
# End-to-end check of unit mode for PHP (wrapper over ext-ffi).
# Usage: tests/e2e_unit_php.sh <zig-anything>   (needs php 8.1+ with ffi, python3 and zig)
set -eu
ZA=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
ROOT=$(pwd)
PY=${PYTHON:-python3}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"
expect_fail() { if "$@" >"$WORK/out.txt" 2>&1; then cat "$WORK/out.txt"; echo "expected failure: $*" >&2; exit 1; fi; }

cp "$ROOT/tests/fixtures/phpkit/phpkit.php" .
"$ZA" bridge phpkit.php --batch slug:s
grep -q '"module": "App\\\\Text"' zig-anything/units/phpkit/unit.json
"$ZA" record phpkit --inputs "$ROOT/tests/fixtures/phpkit/inputs.jsonl"
grep -q '"type":"ArithmeticError"' zig-anything/units/phpkit/cases.jsonl
grep -q '"type":"DivisionByZeroError"' zig-anything/units/phpkit/cases.jsonl
grep -q '"type":"InvalidArgumentException"' zig-anything/units/phpkit/cases.jsonl
expect_fail "$ZA" diff phpkit
cp "$ROOT/tests/fixtures/phpkit/port.zig" zig/phpkit/src/port.zig
"$ZA" diff phpkit
"$ZA" gate phpkit
"$ZA" bench phpkit --min-ms 10
grep -q '"port_native_allocs"' zig-anything/units/phpkit/bench.json

echo "-- a PHP caller requires the wrapper in place of the original"
cat > caller.php <<'PHPEOF'
<?php
require __DIR__ . '/zig/phpkit/php/phpkit_zig.php';
use function App\Text\{slug, clamp, int_div, words};
$out = [slug("Héllo, Wörld!"), clamp(9, 1, 5), int_div(-7, 2), implode('|', words("  a b  c d ")), implode('|', words("x y", 1))];
try { int_div(1, 0); } catch (\DivisionByZeroError $e) { $out[] = 'DivisionByZeroError'; }
try { clamp(1, 5, 2); } catch (\InvalidArgumentException $e) { $out[] = 'InvalidArgumentException:' . $e->getMessage(); }
$b = new App\Text\SlugBatch(["A b", "C--d"]);
$out[] = implode('|', $b->run());
$out[] = function_exists('App\Text\_helper') ? 'original' : 'port';
echo implode(' ', $out), "\n";
PHPEOF
test "$(php caller.php)" = "h-llo-w-rld 5 -3 a|b|c x DivisionByZeroError InvalidArgumentException:lo > hi a-b|c-d port"
echo "-- without the library the wrapper requires the original"
test "$(ZIG_ANYTHING_LIB_PHPKIT=/nonexistent.so php caller.php)" = "h-llo-w-rld 5 -3 a|b|c x DivisionByZeroError InvalidArgumentException:lo > hi a-b|c-d original"
if ZIG_ANYTHING_STRICT=1 ZIG_ANYTHING_LIB_PHPKIT=/nonexistent.so php caller.php >/dev/null 2>&1; then
  echo "strict mode did not refuse the fallback" >&2; exit 1
fi
test "$(ZIG_ANYTHING_MODE=old php caller.php | awk '{print $NF}')" = "original"

echo "-- shadow: runs the original (namespace copy) and the port, logs mismatches"
printf '<?php\nrequire __DIR__ . "/zig/phpkit/php/phpkit_zig.php";\nuse function App\\Text\\{int_div, slug};\necho int_div(-7, 2), " ", slug("A b"), "\\n";\n' > shadow.php
test "$(ZIG_ANYTHING_MODE=shadow ZIG_ANYTHING_SHADOW_LOG="$WORK/shadow.log" php shadow.php)" = "-3 a-b"
test ! -s "$WORK/shadow.log"
sed 's/return @divTrunc(a, b);/return @divFloor(a, b);/' "$ROOT/tests/fixtures/phpkit/port.zig" > zig/phpkit/src/port.zig
"$ZA" build phpkit >/dev/null
test "$(ZIG_ANYTHING_MODE=shadow ZIG_ANYTHING_SHADOW_LOG="$WORK/shadow.log" php shadow.php)" = "-3 a-b"
grep -q '"fn":"int_div","args":\[-7,2\],"original":\["ok","-3"\],"port":\["ok","-4"\]' "$WORK/shadow.log"
cp "$ROOT/tests/fixtures/phpkit/port.zig" zig/phpkit/src/port.zig
"$ZA" build phpkit >/dev/null

echo "-- batch: SlugBatch matches the original loop on all cores"
cat > batch.php <<'PHPEOF'
<?php
require __DIR__ . '/zig/phpkit/php/phpkit_zig.php';
$items = [];
for ($i = 0; $i < 5000; $i++) { $items[] = ["Héllo Wörld", "  a--b ", "x y z", ""][$i % 4] . $i; }
$want = array_map(function ($s) { return strtolower(implode('-', preg_split('/[^A-Za-z0-9]+/', $s, -1, PREG_SPLIT_NO_EMPTY))); }, $items);
foreach ([1, 0] as $t) {
    if ((new App\Text\SlugBatch($items, $t))->run() !== $want) { fwrite(STDERR, "batch differs\n"); exit(1); }
}
echo "batch OK\n";
PHPEOF
php batch.php

echo "-- mutation: truncating toward -inf in int_div is caught in int_div only"
sed 's/return @divTrunc(a, b);/return @divFloor(a, b);/' "$ROOT/tests/fixtures/phpkit/port.zig" > zig/phpkit/src/port.zig
expect_fail "$ZA" diff phpkit --json
$PY - "$WORK/out.txt" <<'PYEOF'
import json, sys
r = json.loads(open(sys.argv[1]).read().rstrip("\n").split("\n")[-1])
bad = sorted({m["func"] for m in r["mismatches"]})
assert bad == ["int_div"], bad
print("mutation caught in", bad)
PYEOF
echo "e2e unit php OK"
