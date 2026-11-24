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
"$ZA" gate shellwords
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
printf 'require_relative "shellwords"\ndef run(xs) = xs.map { |s| Shellwords.shellescape(s) }\nputs run(Array.new(20000) { |i| "it is #{i} $HOME" }).size\n' > app.rb
"$ZA" profile -- ruby app.rb > prof.txt
cat prof.txt
grep -q "port first: Shellwords.shellescape (shellwords.rb:" prof.txt
grep -q -- "--batch shellescape:str" prof.txt
echo "-- batch: ShellescapeBatch and ShellsplitBatch match the original loop, errors included"
"$ZA" refresh shellwords --batch shellescape:str --batch shellsplit:line >/dev/null
"$ZA" build shellwords >/dev/null
ruby -Eutf-8 -e '# encoding: utf-8
require_relative "shellwords"
require_relative "zig/shellwords/ruby/shellwords_zig"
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
test "$(ruby -e 'require_relative "shellwords"; print Shellwords.split(%q{a "b c"}).inspect, " ", "x y".shellsplit.inspect')" = '["a", "b c"] ["x", "y"]'
if ZIG_ANYTHING_STRICT=1 ZIG_ANYTHING_LIB_SHELLWORDS=/nonexistent.so ruby -e 'require_relative "shellwords"; Shellwords.split("a")' 2>/dev/null; then
  echo "enabled module did not use the port" >&2; exit 1
fi
test "$(ZIG_ANYTHING_LIB_SHELLWORDS=/nonexistent.so ruby -e 'require_relative "shellwords"; print Shellwords.split("a b").inspect')" = '["a", "b"]'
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
echo "e2e unit ruby OK"
