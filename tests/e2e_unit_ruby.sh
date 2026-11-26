#!/bin/sh
# End-to-end check of unit mode for Ruby on the standard library's shellwords.
# Usage: tests/e2e_unit_ruby.sh <zig-anything>   (needs ruby, python3 and zig)
set -eu
ZA=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
ROOT=$(pwd)
PY=${PYTHON:-python3}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"
expect_fail() { if "$@" >"$WORK/out.txt" 2>&1; then cat "$WORK/out.txt"; echo "expected failure: $*" >&2; exit 1; fi; }

cp "$(ruby -e 'print $LOAD_PATH.map { |d| File.join(d, "shellwords.rb") }.find { |f| File.exist?(f) }')" shellwords.rb
cp shellwords.rb shellwords.orig
"$ZA" bridge shellwords.rb
echo "-- set the parameter types (shellwords has no type comments)"
$PY - <<'PYEOF'
import json
p = "zig-anything/units/shellwords/unit.json"
u = json.load(open(p))
types = {"shellsplit": ("str", "list[str]"), "shellescape": ("str", "str"), "shelljoin": ("list[str]", "str")}
assert sorted(f["name"] for f in u["functions"]) == sorted(types), [f["name"] for f in u["functions"]]
for f in u["functions"]:
    f["params"][0]["type"], f["returns"] = types[f["name"]]
json.dump(u, open(p, "w"), indent=2)
PYEOF
"$ZA" refresh shellwords
"$ZA" record shellwords --inputs "$ROOT/tests/fixtures/shellwords/inputs.jsonl"
grep -q '"type":"ArgumentError"' zig-anything/units/shellwords/cases.jsonl
expect_fail "$ZA" diff shellwords
cp "$ROOT/tests/fixtures/shellwords/port.zig" zig/shellwords/src/port.zig
"$ZA" diff shellwords
# The same cases with every call on JSON (no C extension, no za_call_v).
ZIG_ANYTHING_TYPED=0 "$ZA" diff shellwords | tail -1
"$ZA" gate shellwords
echo "-- typed calls (the C extension over za_call_v) and JSON calls give the same answers"
ls zig/shellwords/zig-out/lib/za_rb_shellwords.*
cat > edge.rb <<'RBEOF'
# encoding: utf-8
require "./zig/shellwords/ruby/shellwords_zig"
w = ZigAnything_shellwords
def t(name)
  v = yield
  puts "#{name} #{v.inspect} #{v.is_a?(String) ? v.encoding : ''}"
rescue StandardError => e
  puts "#{name} #{e.class}: #{e.message}"
end
t("native") { w.load![:native].nil? ? "off" : "on" }
t("escape") { w.call_port("shellescape", ["it's h\u00e9llo"]) }
t("escape-empty") { w.call_port("shellescape", [""]) }
t("escape-binary") { w.call_port("shellescape", ["\xff".b]) }
t("escape-ascii-binary") { w.call_port("shellescape", ["ab c".b]) }
t("escape-latin1") { w.call_port("shellescape", ["caf\xe9".force_encoding("ISO-8859-1")]) }
t("escape-int") { w.call_port("shellescape", [42]) }
t("escape-nil") { w.call_port("shellescape", [nil]) }
t("split") { w.call_port("shellsplit", ["a 'b c' d\\ e"]) }
t("split-bad") { w.call_port("shellsplit", ["bad 'quote"]) }
t("join") { w.call_port("shelljoin", [["a b", "c", ""]]) }
t("join-empty") { w.call_port("shelljoin", [[]]) }
t("join-mixed") { w.call_port("shelljoin", [["a", 1]]) }
t("join-symbol") { w.call_port("shelljoin", [[:a]]) }
t("arity") { w.call_port("shellescape", ["a", "b"]) }
t("big-int") { w.call_port("shellescape", [1 << 70]) }
t("float") { w.call_port("shellescape", [Float::NAN]) }
RBEOF
ruby edge.rb > typed.txt
ZIG_ANYTHING_TYPED=0 ruby edge.rb > json.txt
cat typed.txt
grep -q "^native \"on\"" typed.txt && grep -q "^native \"off\"" json.txt
tail -n +2 typed.txt > typed.body
tail -n +2 json.txt > json.body
cmp typed.body json.body
echo "-- record --from-tests: calls made by a minitest suite become cases"
cat > test_shellwords.rb <<'RBEOF'
require "minitest/autorun"
require_relative "shellwords"

class TestShellwords < Minitest::Test
  def test_escape
    assert_equal "from\\ tests", Shellwords.shellescape("from tests")
  end

  def test_split
    assert_raises(ArgumentError) { Shellwords.shellsplit("unclosed 'quote") }
  end
end
RBEOF
"$ZA" record shellwords --inputs "$ROOT/tests/fixtures/shellwords/inputs.jsonl" --from-tests -- ruby test_shellwords.rb > ft.txt 2>&1
grep -q "traced 2 distinct call(s) of shellwords" ft.txt
grep -q '{"fn":"shellescape","args":\["from tests"\],"ok":' zig-anything/units/shellwords/cases.jsonl
grep -q '{"fn":"shellsplit","args":\["unclosed '"'"'quote"\],"err":' zig-anything/units/shellwords/cases.jsonl
"$ZA" diff shellwords | tail -1
echo "-- profile: the Ruby tracer counts shellescape calls and says to batch it"
printf 'require_relative "shellwords"\ndef run(xs)\n  xs.map { |s| Shellwords.shellescape(s) }\nend\nputs run(Array.new(20000) { |i| "it is #{i} $HOME" }).size\n' > app.rb
"$ZA" profile -- ruby app.rb > prof.txt
cat prof.txt
grep -q "port first: Shellwords.shellescape (shellwords.rb:" prof.txt
grep -q -- "--batch shellescape:str" prof.txt
echo "-- batch: ShellescapeBatch and ShellsplitBatch match the original loop, errors included"
"$ZA" refresh shellwords --batch shellescape:str --batch shellsplit:line >/dev/null
"$ZA" build shellwords >/dev/null
ruby -Eutf-8 -e '# encoding: utf-8
require "./shellwords"
require "./zig/shellwords/ruby/shellwords_zig"
w = ZigAnything_shellwords
items = Array.new(3000) { |i| ["héllo wörld", "it'"'"'s", "", "a
b", "$HOME", "x;y"][i % 6] + i.to_s }
[1, 0].each do |t|
  raise "escape differs" unless w::ShellescapeBatch.new(items, threads: t).run == items.map { |s| Shellwords.shellescape(s) }
end
lines = ["a b", "c '"'"'d e'"'"'", "x\ y"] * 50
raise "split differs" unless w::ShellsplitBatch.new(lines).run == lines.map { |l| Shellwords.shellsplit(l) }
begin
  w::ShellsplitBatch.new(["ok", "bad '"'"'quote"]).run
  raise "expected ArgumentError"
rescue ArgumentError
end
puts "batch OK"
'

echo "-- enable: Shellwords.split (an alias) and String#shellsplit reach the port"
"$ZA" enable shellwords
test "$(ruby -e 'require "./shellwords"; print Shellwords.split(%q{a "b c"}).inspect, " ", "x y".shellsplit.inspect')" = '["a", "b c"] ["x", "y"]'
if ZIG_ANYTHING_STRICT=1 ZIG_ANYTHING_LIB_SHELLWORDS=/nonexistent.so ruby -e 'require "./shellwords"; Shellwords.split("a")' 2>/dev/null; then
  echo "enabled module did not use the port" >&2; exit 1
fi
test "$(ZIG_ANYTHING_LIB_SHELLWORDS=/nonexistent.so ruby -e 'require "./shellwords"; print Shellwords.split("a b").inspect')" = '["a", "b"]'
"$ZA" disable shellwords
cmp shellwords.rb shellwords.orig

echo "-- mutation: escaping ',' is caught in shellescape and shelljoin only"
sed 's|"_-.,:+/@"|"_-.:+/@"|' "$ROOT/tests/fixtures/shellwords/port.zig" > zig/shellwords/src/port.zig
expect_fail "$ZA" diff shellwords --json
$PY - "$WORK/out.txt" <<'PYEOF'
import json, sys
r = json.loads(open(sys.argv[1]).read().rstrip("\n").split("\n")[-1])
bad = sorted({m["func"] for m in r["mismatches"]})
assert bad == ["shellescape", "shelljoin"], bad
print("mutation caught in", bad)
PYEOF
echo "== stacks: a class in a module, literal defaults, enable prepends to the original class"
mkdir -p "$WORK/rbcls" && cd "$WORK/rbcls"
cp "$ROOT/tests/fixtures/rbstacks/stacks.rb" .
"$ZA" bridge stacks.rb > bridge.txt
grep -q "unit stacks: 2 function" bridge.txt
grep -q "Stacks::Stack#secret is private" bridge.txt
cp "$ROOT/tests/fixtures/rbstacks/port.zig" zig/stacks/src/port.zig
"$ZA" record stacks | tail -1
"$ZA" diff stacks | tail -1
"$ZA" gate stacks | tail -1
"$ZA" enable stacks >/dev/null
out=$(ruby -e 'require "./stacks"
s = Stacks::Stack.new(1)
r = [s.push("x"), s.is_a?(Stacks::Stack), !s.instance_variable_get(:@__za_h).nil?, Stacks::Stack.new.push("y")]
begin; s.push("y"); rescue => e; r << e.class; end
begin; Stacks::Stack.new(1, 2); rescue => e; r << e.class; end
print r.inspect')
test "$out" = "[1, true, true, 1, IndexError, ArgumentError]"
"$ZA" disable stacks >/dev/null
cd "$WORK"
echo "e2e unit ruby OK"
