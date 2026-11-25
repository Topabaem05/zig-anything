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
echo "-- record --from-tests: calls made by node --test become cases"
cat > jskit.test.mjs <<'JSEOF'
import { test } from "node:test";
import assert from "node:assert";
import { words, safeDiv } from "./jskit.ts";
test("words", () => { assert.deepStrictEqual(words("  from   tests "), ["from", "tests"]); });
test("div", () => { assert.throws(() => safeDiv(1, 0)); });
JSEOF
"$ZA" record jskit --from-tests -- node --experimental-strip-types --no-warnings --test jskit.test.mjs > ft.txt 2>&1
grep -q "traced 2 distinct call(s) of jskit" ft.txt
grep -q '{"fn":"words","args":\["  from   tests "\],"ok":\["from","tests"\]}' zig-anything/units/jskit/cases.jsonl
grep -q '{"fn":"safeDiv","args":\[1.0,0.0\],"err":' zig-anything/units/jskit/cases.jsonl
"$ZA" diff jskit | tail -1
echo "-- --pin-clock: Date and Math.random are fixed for the original and the port"
cp "$ROOT/tests/fixtures/clockkit/clockjs.ts" .
"$ZA" bridge clockjs.ts >/dev/null
"$ZA" record clockjs --count 15 --pin-clock > rec.txt
grep -q " 0 flaky" rec.txt
grep -q '{"fn":"isoDay","args":\[\],"ok":"2023-11-14"}' zig-anything/units/clockjs/cases.jsonl
cp "$ROOT/tests/fixtures/clockkit/port_js.zig" zig/clockjs/src/port.zig
"$ZA" diff clockjs
echo "-- profile: Node CPU profile finds words in the hot loop"
cat > app.mjs <<'JSEOF'
import { words } from "./jskit.ts";
let n = 0;
for (let i = 0; i < 200000; i++) n += words("héllo wörld " + i + " a b c").length;
console.log(n);
JSEOF
"$ZA" profile -- node --experimental-strip-types --no-warnings app.mjs > prof.txt
cat prof.txt
grep -q "words (jskit.ts:" prof.txt
echo "-- batch: WordsBatch and SafeDivBatch match the original loop, errors included"
"$ZA" refresh jskit --batch words:s --batch safeDiv:b >/dev/null
"$ZA" build jskit >/dev/null
cat > batch.mjs <<'JSEOF'
import * as w from "./zig/jskit/js/jskit.zig.mjs";
import * as o from "./jskit.ts";
const items = Array.from({ length: 3000 }, (_, i) => ["héllo wörld", "  a  b\u2028c ", "日本 語", ""][i % 4] + " x" + i);
if (JSON.stringify(new w.WordsBatch(items).run()) !== JSON.stringify(items.map((s) => o.words(s)))) throw new Error("words batch differs");
const ds = [1, 2, -4, 8];
if (JSON.stringify(new w.SafeDivBatch(ds).run(10)) !== JSON.stringify(ds.map((b) => o.safeDiv(10, b)))) throw new Error("safeDiv batch differs");
let msg = "";
try { new w.SafeDivBatch([1, 0, 2]).run(10); } catch (e) { msg = e.name; }
let want = "";
try { [1, 0, 2].map((b) => o.safeDiv(10, b)); } catch (e) { want = e.name; }
if (msg !== want) throw new Error("batch error " + msg + " != " + want);
console.log("batch OK");
JSEOF
node --experimental-strip-types --no-warnings batch.mjs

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
echo "== asynckit: async functions return Promises; errors are rejections"
mkdir -p "$WORK/async" && cd "$WORK/async"
cp "$ROOT/tests/fixtures/asynckit/asynckit.ts" .
"$ZA" bridge asynckit.ts >/dev/null
cp "$ROOT/tests/fixtures/asynckit/port.zig" zig/asynckit/src/port.zig
"$ZA" record asynckit | tail -1
grep -q '"fn":"safeDiv","args":\[[^]]*,0.0\],"err":{"type":"RangeError"' zig-anything/units/asynckit/cases.jsonl
"$ZA" diff asynckit | tail -1
"$ZA" enable asynckit >/dev/null
cat > t.mjs <<'JSEOF'
import { double, safeDiv, plain } from "./asynckit.ts";
const p = double(21);
if (!(p instanceof Promise) || (await p) !== 42) throw new Error("double");
let name = "";
try { await safeDiv(1, 0); } catch (e) { name = e.name; }
if (name !== "RangeError") throw new Error("rejection: " + name);
if (plain(1) !== 2) throw new Error("plain");
console.log("async wrappers return Promises and reject with the original's error");
JSEOF
node t.mjs
"$ZA" disable asynckit >/dev/null
cd "$WORK"
echo "== record --module and --resolve-from: built output, packages from another node_modules"
mkdir -p "$WORK/jsmod/app/src" "$WORK/jsmod/app/dist" "$WORK/jsmod/shared/node_modules/padkit" && cd "$WORK/jsmod/app"
printf '{"name":"padkit","type":"module","main":"index.js"}\n' > ../shared/node_modules/padkit/package.json
printf 'export const pad = (s, n) => s.padStart(n, "*");\n' > ../shared/node_modules/padkit/index.js
printf 'import { pad } from "padkit";\n\nexport function label(n: number): string {\n  return pad(String(n), 6);\n}\n' > src/fmt.ts
printf 'import { pad } from "padkit";\nexport function label(n) {\n  return pad(String(n), 6);\n}\n' > dist/fmt.js
"$ZA" bridge src/fmt.ts >/dev/null
expect_fail "$ZA" record fmt
"$ZA" record fmt --module dist/fmt.js --resolve-from ../shared --node-args "--no-warnings" | tail -1
grep -q '"fn":"label","args":\[0.0\],"ok":"\*\*\*\*\*0"' zig-anything/units/fmt/cases.jsonl
cd "$WORK"
echo "== stacks: a class (method-call scripts), objects in the wasm port, enable"
mkdir -p "$WORK/jscls" && cd "$WORK/jscls"
cp "$ROOT/tests/fixtures/jsstacks/stacks.ts" .
"$ZA" bridge stacks.ts > bridge.txt
grep -q "Stack(capacity: number) -> Stack" bridge.txt
grep -q "Stack.make is static" bridge.txt
cp "$ROOT/tests/fixtures/jsstacks/port.zig" zig/stacks/src/port.zig
"$ZA" record stacks | tail -1
"$ZA" diff stacks | tail -1
"$ZA" gate stacks | tail -1
"$ZA" enable stacks >/dev/null
cat > t.mjs <<'JSEOF'
import { Stack, half } from "./stacks.ts";
const s = new Stack(2);
if (s.push("a") !== 1 || s.push("b") !== 2 || s.peek() !== "b" || s.__zaH === undefined) throw new Error("state");
let name = "";
try { s.push("c"); } catch (e) { name = e.name; }
if (name !== "RangeError") throw new Error("full: " + name);
if (s.pop() !== "b" || s.pop() !== "a" || s.pop() !== null || half(3) !== 1.5) throw new Error("pops");
console.log("Stack objects in the port behave like the original");
JSEOF
node t.mjs
"$ZA" disable stacks >/dev/null
cd "$WORK"
echo "e2e unit js OK"
