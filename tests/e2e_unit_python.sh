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
INPUTS="$ROOT/tests/fixtures/colorsys/inputs.jsonl"
"$ZA" record colorsys --inputs "$INPUTS"
echo "-- the stub port must fail"
expect_fail "$ZA" diff colorsys
grep -q NotImplementedError "$WORK/out.txt"
echo "-- the real port must match"
cp "$ROOT/tests/fixtures/colorsys/port.zig" zig/colorsys/src/port.zig
"$ZA" diff colorsys
echo "-- recording is deterministic"
cp zig-anything/units/colorsys/cases.jsonl cases1.jsonl
"$ZA" record colorsys --inputs "$INPUTS" >/dev/null
cmp cases1.jsonl zig-anything/units/colorsys/cases.jsonl
echo "-- map: every unit at a glance, --check fails on a stale recording"
"$ZA" map --write --check >/dev/null
grep -q '| colorsys | python | `colorsys.py`' zig/PORT_MAP.md
cp colorsys.py colorsys.keep
printf '\n# upstream change\n' >> colorsys.py
expect_fail "$ZA" map --check
grep -q 'changed\*\*: record again' "$WORK/out.txt"
cp colorsys.keep colorsys.py
"$ZA" map --check >/dev/null
echo "-- clean removes build outputs only; build brings them back"
"$ZA" clean colorsys --dry-run | grep -q "would remove zig/colorsys/zig-out"
"$ZA" clean colorsys >/dev/null
test ! -e zig/colorsys/zig-out
test -f zig/colorsys/src/port.zig
"$ZA" build colorsys >/dev/null
echo "-- gate, fuzz, bench, report"
"$ZA" gate colorsys
"$ZA" fuzz colorsys --cases 100 --seed 7 --no-build
"$ZA" bench colorsys --min-ms 20 --no-build
grep -q '"port_native_allocs"' zig-anything/units/colorsys/bench.json
grep -q '"port_host_peak"' zig-anything/units/colorsys/bench.json
"$ZA" report colorsys
grep -q "cases match" zig-anything/units/colorsys/report/REPORT.md
grep -q "<svg" zig-anything/units/colorsys/report/card.svg
echo "-- gate fails on a stub left in port.zig"
cp zig/colorsys/src/port.zig port.keep
printf '\npub fn extra() !void {\n    return error.NotImplementedError;\n}\n' >> zig/colorsys/src/port.zig
expect_fail "$ZA" gate colorsys
grep -q "FAIL implemented" "$WORK/out.txt"
cp port.keep zig/colorsys/src/port.zig
echo "-- tune: every build must match; --apply saves the pick"
"$ZA" tune colorsys --optimize ReleaseSafe,ReleaseSmall --cpu baseline --allocator smp,c --min-ms 10 --repeat 1 --goal size --apply
grep -q '"optimize": "ReleaseSmall"' zig-anything/units/colorsys/unit.json
grep -q '"schema": "zig-anything/tune@1"' zig-anything/units/colorsys/tune.json
grep -q 'zart.AllocatorKind = .smp;' zig/colorsys/src/bridge.zig
"$ZA" diff colorsys --no-build >/dev/null
echo "-- tune never picks a build that does not match"
cp zig/colorsys/src/port.zig port.keep
sed "s/return .{ fl(y), fl(i), fl(q) };/return .{ fl(i), fl(y), fl(q) };/" port.keep > zig/colorsys/src/port.zig
expect_fail "$ZA" tune colorsys --optimize ReleaseSafe --cpu baseline --allocator smp --min-ms 10 --repeat 1
grep -q "no build matched" "$WORK/out.txt"
cp port.keep zig/colorsys/src/port.zig
echo "-- package: pip installs the port with its library"
"$ZA" package colorsys
$PY -m pip install -q --disable-pip-version-check --target "$WORK/site" dist/colorsys-zig >/dev/null 2>&1
test "$(cd / && PYTHONPATH="$WORK/site" ZIG_ANYTHING_STRICT=1 $PY -c 'import colorsys_zig as c; print(c.rgb_to_hsv(0.2, 0.4, 0.4))')" = "(0.5, 0.5, 0.4)"
if (cd / && PYTHONPATH="$WORK/site" ZIG_ANYTHING_STRICT=1 ZIG_ANYTHING_LIB_COLORSYS=/nonexistent.so $PY -c 'import colorsys_zig as c; c.rgb_to_hsv(0.1, 0.2, 0.3)') 2>/dev/null; then
  echo "the installed package did not use its library" >&2; exit 1
fi
echo "-- enable routes callers to the port"
"$ZA" enable colorsys
test "$($PY -c 'import colorsys; print(colorsys.rgb_to_hsv(0.2, 0.4, 0.4))')" = "(0.5, 0.5, 0.4)"
if ZIG_ANYTHING_STRICT=1 ZIG_ANYTHING_LIB_COLORSYS=/nonexistent.so $PY -c 'import colorsys; colorsys.rgb_to_hsv(0.1, 0.2, 0.3)' 2>/dev/null; then
  echo "enabled module did not use the port" >&2; exit 1
fi
ZIG_ANYTHING_LIB_COLORSYS=/nonexistent.so $PY -c 'import colorsys; colorsys.rgb_to_hsv(0.1, 0.2, 0.3)'
echo "-- refresh_config: switching to old mode at run time reaches the original"
ZIG_ANYTHING_STRICT=1 $PY -c '
import os, sys, colorsys
w = sys.modules["_za_wrapper_colorsys"]
assert colorsys.rgb_to_hsv(0.2, 0.4, 0.4) == (0.5, 0.5, 0.4) and w._fast[0]
os.environ["ZIG_ANYTHING_MODE"] = "old"
w.refresh_config()
assert not w._fast[0] and colorsys.rgb_to_hsv(0.2, 0.4, 0.4) == (0.5, 0.5, 0.4)
'
"$ZA" diff colorsys --no-build >/dev/null
"$ZA" disable colorsys
cmp colorsys.py colorsys.orig

echo "== textkit (typed: str, list, dict, errors)"
cp "$ROOT/tests/fixtures/textkit/textkit.py" .
"$ZA" bridge textkit.py >/dev/null
"$ZA" record textkit
cp "$ROOT/tests/fixtures/textkit/port.zig" zig/textkit/src/port.zig
"$ZA" diff textkit
echo "-- record --from-tests: calls made by the project's own tests become cases"
cat > test_textkit.py <<'PYEOF'
import unittest
import textkit
from textkit import slug, split_words


class T(unittest.TestCase):
    def test_slug(self):
        self.assertEqual(slug("Tëst  Suite, 2024!"), "t-st-suite-2024")
        self.assertEqual(textkit.slug(s="--From--Tests--"), "from-tests")

    def test_split(self):
        self.assertEqual(split_words("one two three", limit=2), ["one", "two"])
        with self.assertRaises(ValueError):
            split_words("x", -7)


if __name__ == "__main__":
    unittest.main()
PYEOF
"$ZA" record textkit --from-tests -- $PY -m unittest -q test_textkit > ft.txt 2>&1
grep -q "traced 4 distinct call(s) of textkit" ft.txt
grep -q '{"fn":"slug","args":\["--From--Tests--"\],"ok":"from-tests"}' zig-anything/units/textkit/cases.jsonl
grep -q '{"fn":"split_words","args":\["x",-7\],"err":' zig-anything/units/textkit/cases.jsonl
"$ZA" diff textkit | tail -1
echo "-- profile: finds slug in the hot loop and says to batch it"
cat > app.py <<'PYEOF'
from textkit import slug, vowels

def build(ts):
    return {slug(t): vowels(t) for t in ts}

print(len(build(["Héllo Wörld %d again and again" % i for i in range(20000)])))
PYEOF
"$ZA" profile -- $PY app.py > prof.txt
cat prof.txt
grep -q "port first: slug (textkit.py:" prof.txt
grep -q "zig-anything bridge textkit.py --fn slug --batch slug:s" prof.txt
grep -q '"schema": "zig-anything/profile@1"' zig-anything/profile.json
echo "-- batch: SlugBatch and SplitWordsBatch match the original loop, errors included"
expect_fail "$ZA" refresh textkit --batch slug:nope
"$ZA" refresh textkit --batch slug:s --batch split_words:s --batch clamp:x --batch mean:xs >/dev/null
"$ZA" build textkit >/dev/null
$PY - <<'PYEOF'
import importlib.util, sys
sys.path.insert(0, "zig/textkit/python")
import textkit_zig as w
spec = importlib.util.spec_from_file_location("orig_textkit", "textkit.py")
o = importlib.util.module_from_spec(spec)
spec.loader.exec_module(o)
items = [["Héllo Wörld", "  a--b ", "日本 語", "", "x y z"][i % 5] + str(i) for i in range(3000)]
for threads in (1, 0):
    assert w.SlugBatch(items, threads=threads).run() == [o.slug(s) for s in items]
    assert w.SplitWordsBatch(items, threads=threads).run(2) == [o.split_words(s, 2) for s in items]
try:
    w.SplitWordsBatch(items).run(-1)
    raise SystemExit("expected ValueError")
except ValueError as e:
    assert str(e) == "negative limit", e
with w.SlugBatch([]) as b:
    assert b.run() == [] and len(b) == 0
# run_array: number results as array.array, with no int/float per item.
import array, math, threading
nums = list(range(-20000, 20000))
for threads in (1, 0):
    for gil in (None, True, False):
        a = w.ClampBatch(nums, threads=threads, release_gil=gil).run_array(-50, 50)
        assert type(a) is array.array and a.typecode == "q" and a.tolist() == [o.clamp(x, -50, 50) for x in nums]
lists = [[float(j) * 0.5 for j in range(i % 7 + 1)] for i in range(2000)] + [[float("nan")]]
got = w.MeanBatch(lists).run_array()
want = [o.mean(x) for x in lists]
assert got.typecode == "d" and all(x == y or (x != x and y != y) for x, y in zip(got, want))
try:
    w.MeanBatch([[1.0], []]).run_array()
    raise SystemExit("expected ZeroDivisionError")
except ZeroDivisionError:
    pass
try:
    w.SlugBatch(items[:3]).run_array()
    raise SystemExit("expected TypeError")
except TypeError:
    pass
# Runs of one batch object from several threads take turns.
cb = w.ClampBatch(nums, release_gil=True)
want_c = cb.run(-50, 50)
bad = []
def go():
    for _ in range(20):
        if cb.run(-50, 50) != want_c or cb.run_array(-50, 50).tolist() != want_c:
            bad.append(1)
ts = [threading.Thread(target=go) for _ in range(4)]
[t.start() for t in ts]
[t.join() for t in ts]
assert not bad
import os
os.environ["ZIG_ANYTHING_MODE"] = "old"
w.refresh_config()
assert w.SlugBatch(items[:5]).run() == [o.slug(s) for s in items[:5]]
assert w.ClampBatch(nums[:9]).run_array(-3, 3).tolist() == [o.clamp(x, -3, 3) for x in nums[:9]]
print("batch OK")
PYEOF
echo "-- mutation: naive summation must be caught in mean() only"
grep -v 'total += c;' "$ROOT/tests/fixtures/textkit/port.zig" > zig/textkit/src/port.zig
expect_fail "$ZA" diff textkit --json
$PY - "$WORK/out.txt" <<'PYEOF'
import json, sys
r = json.loads(open(sys.argv[1]).read().rstrip("\n").split("\n")[-1])
bad = sorted({m["func"] for m in r["mismatches"]})
assert bad == ["mean"], bad
print("mutation caught in", bad)
PYEOF
echo "== clockkit (--pin-clock: time, random, datetime)"
cp "$ROOT/tests/fixtures/clockkit/clockkit.py" .
"$ZA" bridge clockkit.py >/dev/null
"$ZA" record clockkit --count 20 > rec.txt
grep -q "[1-9][0-9]* flaky" rec.txt
"$ZA" record clockkit --count 20 --pin-clock > rec.txt
grep -q " 0 flaky" rec.txt
grep -q '"pin_clock": true' zig-anything/units/clockkit/unit.json
grep -q '"ok":"a-1700000000-' zig-anything/units/clockkit/cases.jsonl
cp "$ROOT/tests/fixtures/clockkit/port.zig" zig/clockkit/src/port.zig
"$ZA" diff clockkit
echo "-- a port that ignores the pinned random numbers fails"
sed 's/return x + zart.random();/return x + 0.5;/' "$ROOT/tests/fixtures/clockkit/port.zig" > zig/clockkit/src/port.zig
expect_fail "$ZA" diff clockkit
grep -q "MISMATCH jitter" "$WORK/out.txt"
echo "-- analyze <folder>: a port plan in dependency order, cycles as one piece"
mkdir -p plan/app/util plan/tests && cd plan
printf 'def slug(s: str) -> str:\n    return "-".join(s.lower().split())\n' > app/util/text.py
printf 'from app.util import text\nfrom .stats import mean\n\ndef title(s: str) -> str:\n    return text.slug(s).upper()\n' > app/report.py
printf 'from . import report\n\ndef mean(xs: list[float]) -> float:\n    return sum(xs) / len(xs)\n' > app/stats.py
printf 'from app.report import title\nprint(title("a b"))\n' > app/main.py
printf 'def test_x():\n    pass\n' > tests/test_text.py
"$ZA" analyze . --write > plan.txt
cat plan.txt
grep -q '^| 1 | `app/util/text.py` | 1 | 0 | - |$' plan.txt
grep -q '^| 2 | `app/report.py`, `app/stats.py` | 2 | 0 | 1 |$' plan.txt
grep -q '^| 3 | `app/main.py` | 0 | 0 | 2 |$' plan.txt
! grep -q test_text plan.txt
test -f zig-anything/PLAN.md
"$ZA" analyze . --json | $PY -c 'import json,sys; p=json.load(sys.stdin); assert len(p["pieces"]) == 3, p["pieces"]'
cd ..
echo "== kwkit: keyword-only and default parameters, keyword --inputs"
mkdir -p "$WORK/kw" && cd "$WORK/kw"
cp "$ROOT/tests/fixtures/kwkit/kwkit.py" "$ROOT/tests/fixtures/kwkit/in.jsonl" .
"$ZA" bridge kwkit.py >/dev/null
cp "$ROOT/tests/fixtures/kwkit/port.zig" zig/kwkit/src/port.zig
"$ZA" record kwkit --inputs in.jsonl | tail -1
grep -q '{"fn":"poly","args":\[2.0,1.0,0.5\],"ok":2.5}' zig-anything/units/kwkit/cases.jsonl
grep -q "got an unexpected keyword argument 'nope'" zig-anything/units/kwkit/cases.jsonl
"$ZA" diff kwkit | tail -1
$PY - <<'PYEOF'
import sys
sys.path.insert(0, "."); sys.path.insert(0, "zig/kwkit/python")
import kwkit, kwkit_zig as w
calls = [("poly", (2.0,), {}), ("poly", (2.0,), {"b": 1.5}), ("poly", (), {"x": 1.0, "a": 2.0, "b": 3.0}),
         ("poly", (1.0, 2.0, 3.0), {}), ("poly", (1.0,), {"c": 1}), ("clamp", (500,), {"hi": 200}),
         ("clamp", (5, 9), {"hi": 1}), ("clamp", (1, 2, 3, 4), {}), ("clamp", (), {"x": 7, "lo": 1, "hi": 3})]
def run(f, a, k):
    try:
        return ("ok", f(*a, **k))
    except Exception as e:
        return ("err", type(e).__name__, str(e))
for name, a, k in calls:
    want, got = run(getattr(kwkit, name), a, k), run(getattr(w, name), a, k)
    assert want == got, (name, a, k, want, got)
print("keyword calls match the original, errors included")
PYEOF
"$ZA" shadow kwkit | tail -1
sed -i.bak 's/return a \* x + b;/return a * x + b + 1;/' zig/kwkit/src/port.zig
"$ZA" build kwkit >/dev/null
rm -f zig-anything/units/kwkit/shadow.log
$PY -c 'import sys; sys.path.insert(0, "."); sys.path.insert(0, "zig/kwkit/python"); import kwkit_shadow as s; assert s.poly(2.0) == 2.0 and s.clamp(500, hi=120) == 120'
grep -q '"fn":"poly"' zig-anything/units/kwkit/shadow.log
! grep -q '"fn":"clamp"' zig-anything/units/kwkit/shadow.log
echo "== stacks: a class (scripts of method calls), objects live in Zig"
mkdir -p "$WORK/cls" && cd "$WORK/cls"
cp "$ROOT/tests/fixtures/stacks/stacks.py" .
"$ZA" bridge stacks.py >/dev/null
grep -q "pub const Stack = struct" zig/stacks/src/port.zig
cp "$ROOT/tests/fixtures/stacks/port.zig" zig/stacks/src/port.zig
"$ZA" record stacks | tail -1
grep -q '"fn":"Stack","args":\[\[' zig-anything/units/stacks/cases.jsonl
"$ZA" diff stacks | tail -1
"$ZA" gate stacks | tail -1
$PY - <<'PYEOF'
import sys, gc, ctypes, os
sys.path.insert(0, "."); sys.path.insert(0, "zig/stacks/python")
import stacks_zig as w
s = w.Stack(2)
assert (s.push("a"), s.push("b"), s.peek(), s.size()) == (1, 2, "b", 2)
try:
    s.push("c"); raise SystemExit("no OverflowError")
except OverflowError as e:
    assert str(e) == "stack is full"
assert (s.pop(), s.pop(), s.pop()) == ("b", "a", None)
assert w.Stack(capacity=3).push("x") == 1
class St(ctypes.Structure):
    _fields_ = [(n, ctypes.c_uint64) for n in ("calls", "allocs", "bytes", "live", "peak")]
st = St(); w._lib.za_stats(ctypes.byref(st)); live0 = st.live
for i in range(500):
    o = w.Stack(4); o.push("x" * 100)
del o; gc.collect()
w._lib.za_stats(ctypes.byref(st)); assert st.live == live0, (st.live, live0)
# Native objects: methods are method descriptors, the constructor and
# __del__ native too; calls they do not take go to the JSON path, so the
# answers match the JSON-path methods exactly.
assert type(w.Stack.__dict__["push"]).__name__ == "method_descriptor"
assert type(w.Stack.__dict__["__del__"]).__name__ == "method_descriptor"
o = w.Stack(2); o.__del__(); o.__del__()
def script(S):
    out = []
    s = S(2)
    for f in (lambda: s.push("a"), lambda: s.push(5), lambda: s.push("a", "b"), lambda: s.push(item="k"),
              lambda: s.push("\ud800"), lambda: s.push(None), lambda: s.pop(), lambda: s.peek(), lambda: s.size(),
              lambda: s.push("b"), lambda: s.push("c"), lambda: S(0), lambda: S(2.5), lambda: S(True),
              lambda: S(1 << 70), lambda: S(capacity=1).push("x")):
        try:
            out.append(("ok", f()))
        except Exception as e:  # noqa: BLE001
            out.append((type(e).__name__, str(e)))
    return out
def live():  # without this thread's scratch arena, which keeps what calls needed
    gc.collect(); w._lib.za_stats_reset(); w._lib.za_stats(ctypes.byref(st)); return st.live
live0 = live()
nat = script(w.Stack)
for cls, _n, _c, _jn, jm in w._classes:
    for m, f in jm.items():
        setattr(cls, m, f)
w._native_new.clear()
assert type(w.Stack.__dict__["push"]).__name__ == "function"
jp = script(w.Stack)
assert nat == jp, (nat, jp)
assert live() == live0
os.environ["ZIG_ANYTHING_MODE"] = "old"; w.refresh_config()
assert type(w.Stack(2)).__module__ != w.__name__
print("Stack objects behave like the original and free their memory; native and JSON paths agree")
PYEOF
cd "$WORK"
echo "e2e unit python OK"
