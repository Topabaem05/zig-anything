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
echo "-- Node-API batches: native items on threads, runArray, the wasm batch for the rest; same results without the addon"
"$ZA" refresh jskit --batch words:s --batch safeDiv:b --batch clamp:x --batch sum:xs >/dev/null
"$ZA" build jskit >/dev/null
cat > nbatch.mjs <<'JSEOF'
import * as w from "./zig/jskit/js/jskit.zig.mjs";
import * as o from "./jskit.ts";
const napi = process.env.ZIG_ANYTHING_NAPI !== "0";
const d = (v) => w.__zaDumps(v);
const out = (...a) => console.log(a.map((x) => (typeof x === "string" ? x : d(x))).join(" "));
const fail = (m) => { throw new Error(m); };
const errOf = (f) => { try { return ["ok", d(f())]; } catch (e) { return ["err", e.name + ": " + e.message]; } };
const xs = Array.from({ length: 5000 }, (_, i) => (i % 7 === 0 ? -0 : i % 11 === 0 ? NaN : (i % 200) - 100.5));
const want = xs.map((x) => o.clamp(x, -50, 50));
for (const t of [0, 1, 4]) {
  const b = new w.ClampBatch(xs, { threads: t });
  if ((b.nh !== null) !== napi) fail("ClampBatch native " + (b.nh !== null));
  if (d(b.run(-50, 50)) !== d(want)) fail("clamp batch differs, threads " + t);
  const a = b.runArray(-50, 50);
  if (!(a instanceof Float64Array) || d(Array.from(a)) !== d(want)) fail("clamp runArray, threads " + t);
  const e = errOf(() => b.run(5, 1)), we = errOf(() => xs.map((x) => o.clamp(x, 5, 1)));
  if (e[0] !== "err" || e[1] !== we[1]) fail("clamp batch error " + e + " != " + we);
  b.close();
}
const lists = Array.from({ length: 3000 }, (_, i) => Array.from({ length: i % 50 }, (_, j) => j * 0.1 - i));
const sb = new w.SumBatch(lists, 4);
if ((sb.nh !== null) !== napi) fail("SumBatch native");
if (d(sb.run()) !== d(lists.map(o.sum))) fail("sum batch differs");
out("sum", sb.runArray().constructor.name, Array.from(sb.runArray()).slice(0, 5));
// Items or arguments the addon leaves to JSON: the wasm batch, same answers.
if (new w.SumBatch([[1, 2], ["a"]]).nh !== null) fail("SumBatch of strings is native");
out("sum strings", errOf(() => new w.SumBatch([[1, 2], ["a"], [, 3]]).run()));
out("clamp string arg", errOf(() => new w.ClampBatch([1, 2]).run("a", 5)));
out("clamp args", errOf(() => new w.ClampBatch([1, 2, 30]).run(0, 10, 99)));
// Single calls with number[]: one Float64Array; a typed array of the caller keeps the JSON path.
out("sum call", w.sum([1.5, 2, -0]), o.sum([1.5, 2, -0]), errOf(() => w.sum(new Float64Array([1, 2]))), errOf(() => w.sum([1, , 2])));
const sd = new w.SafeDivBatch([1, 2, -4, 0, 8]);
out("safeDiv", errOf(() => sd.run(10)), errOf(() => new w.SafeDivBatch([1, -1]).run(-0)));
const wb = new w.WordsBatch(["a b", " c "]);
if (wb.nh !== null) fail("WordsBatch is native");
out("words", wb.run(), errOf(() => wb.runArray()));
console.log("nbatch OK");
JSEOF
node --experimental-strip-types --no-warnings nbatch.mjs > nb_on.txt
ZIG_ANYTHING_NAPI=0 node --experimental-strip-types --no-warnings nbatch.mjs > nb_off.txt
cat nb_on.txt
cmp nb_on.txt nb_off.txt

echo "-- package: an npm package with the wasm module and the host's Node-API addon"
"$ZA" package jskit
test "$(cd / && node -e "import('$WORK/dist/jskit-zig/index.mjs').then(m => console.log(Object.is(m.safeDiv(-1, 2), -0), m.utf16Length('a\u{1F600}')))")" = "true 3"
HOST=$(node -p 'process.platform + "-" + process.arch')
case "$HOST" in
darwin-arm64|darwin-x64|linux-x64|linux-arm64)
  ls dist/jskit-zig/napi/$HOST/libza_jskit_napi.* >/dev/null
  grep -q '"napi"' dist/jskit-zig/package.json
  test "$(cd / && node -e "import('$WORK/dist/jskit-zig/index.mjs').then(m => console.log(new m.SumBatch([[1, 2], [3]]).nh !== null, String(m.sum([1, 2]))))")" = "true 3"
  OTHER=$(test "$HOST" = linux-x64 && echo darwin-arm64 || echo linux-x64)
  "$ZA" package jskit --napi "$OTHER" --out dist/cross | grep -q "Node-API addons for $OTHER"
  ls dist/cross/napi/$OTHER/libza_jskit_napi.* >/dev/null
  test ! -d dist/cross/napi/$HOST
  # No addon for this machine: the wasm module runs.
  test "$(cd / && node -e "import('$WORK/dist/cross/index.mjs').then(m => console.log(new m.SumBatch([[1, 2], [3]]).nh === null, String(m.sum([1, 2]))))")" = "true 3"
  ;;
esac
"$ZA" package jskit --napi none --out dist/plain >/dev/null
test ! -d dist/plain/napi
expect_fail "$ZA" package jskit --napi win32-x64 --out dist/win
grep -q "node.lib" "$WORK/out.txt"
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
if (s.push("a") !== 1 || s.push("b") !== 2 || s.peek() !== "b") throw new Error("state");
let name = "";
try { s.push("c"); } catch (e) { name = e.name; }
if (name !== "RangeError") throw new Error("full: " + name);
if (s.pop() !== "b" || s.pop() !== "a" || s.pop() !== null || half(3) !== 1.5) throw new Error("pops");
// Calls the addon's objects send to the JSON path (in the addon): the same
// answers as the wasm objects (ZIG_ANYTHING_NAPI=0 below).
const t = new Stack(3);
for (const f of [() => t.push(5), () => t.push("a", "b"), () => t.push(), () => t.push("\ud800"), () => t.push(null),
                 () => t.size(), () => t.pop(), () => t.pop(), () => new Stack(0), () => new Stack("x"), () => new Stack(),
                 () => new Stack(2, 3).push("y")]) {
  try { console.log("ok", JSON.stringify(f())); } catch (e) { console.log(e.name, e.message); }
}
console.log("Stack objects in the port behave like the original");
JSEOF
node t.mjs > obj_on.txt
ZIG_ANYTHING_NAPI=0 node t.mjs > obj_off.txt
cat obj_on.txt
cmp obj_on.txt obj_off.txt
cat > gc.mjs <<'JSEOF'
import { Stack } from "./stacks.ts";
import { Worker, isMainThread, parentPort } from "node:worker_threads";
const big = "x".repeat(10000);
const churn = (n) => { for (let i = 0; i < n; i++) new Stack(4).push(big); };
const settle = async () => { globalThis.gc(); await new Promise((r) => setTimeout(r, 30)); globalThis.gc(); };
if (isMainThread) {
  churn(20000); await settle();
  const r0 = process.memoryUsage().rss;
  for (let k = 0; k < 10; k++) { churn(20000); await settle(); }
  const grew = (process.memoryUsage().rss - r0) / 1048576;
  if (grew > 64) throw new Error("objects not freed: rss +" + grew.toFixed(0) + " MiB");
  const w = new Worker(new URL(import.meta.url));
  w.on("message", (m) => { if (m !== "2,b,a") throw new Error("worker: " + m); console.log("objects freed when collected; worker objects OK"); });
  await new Promise((r) => w.on("exit", r));
} else {
  const s = new Stack(3); s.push("a"); s.push("b");
  parentPort.postMessage([s.size(), s.pop(), s.peek()].join(","));
}
JSEOF
node --expose-gc gc.mjs
"$ZA" disable stacks >/dev/null
cd "$WORK"
echo "e2e unit js OK"
