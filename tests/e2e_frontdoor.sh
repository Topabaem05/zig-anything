#!/bin/sh
# End-to-end check of whole-app porting step by step: front door, wire, lift.
# Usage: tests/e2e_frontdoor.sh <zig-anything>   (needs zig and python3; node and npm for app package)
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

if command -v npm >/dev/null 2>&1 && command -v node >/dev/null 2>&1; then
  echo "-- app package: an npm package of the front door (two subcommands in Zig, the rest falls back)"
  "$ZA" app package --dry-run --bin tcli > dry.txt
  grep -q "native/" dry.txt && grep -q "original/tcli.py" dry.txt && grep -q "bin/tcli.js" dry.txt
  test ! -e dist/tcli-zig
  "$ZA" app package --bin tcli --platforms host,linux-x64,linux-arm64 | tail -1
  P=dist/tcli-zig
  test -x $P/native/linux-x64/tcli && test -x $P/native/linux-arm64/tcli && test -f $P/original/tcli.py
  grep -q '"bin": {"tcli": "bin/tcli.js"}' $P/package.json
  grep -q '"kind": "files"' $P/zig-anything.json
  (cd $P && npm pack --silent >/dev/null)
  mkdir -p "$WORK/inst" && (cd "$WORK/inst" && npm init -y >/dev/null && npm install --ignore-scripts --offline --no-audit --no-fund "$WORK/$P/tcli-zig-0.1.0.tgz" >/dev/null) </dev/null
  T="$WORK/inst/node_modules/.bin/tcli"
  test "$("$T" upper a b </dev/null)" = "A B"
  : > "$WORK/fb.log"
  ZIG_ANYTHING_FALLBACK_LOG="$WORK/fb.log" "$T" div 1 0 </dev/null > /dev/null 2>&1 && { echo "div 1 0 should fail" >&2; exit 1; }
  ZIG_ANYTHING_FALLBACK_LOG="$WORK/fb.log" "$T" upper q </dev/null > /dev/null
  grep -qx div "$WORK/fb.log" && ! grep -qx upper "$WORK/fb.log"
  "$ZA" app replay -- "$T" </dev/null | tail -1
  ZIG_ANYTHING_NATIVE=0 "$ZA" app replay -- "$T" </dev/null | tail -1
  echo "installed package: native for upper/len, the packaged original for the rest; replay matches both ways"
fi

echo "-- port the rest; lift succeeds and the lifted program matches alone"
"$ZA" app wire --commands div words copy now _none _default
"$ZA" app lift
test -x zig/app-lifted/zig-out/bin/app
"$ZA" app replay -- ./zig/app-lifted/zig-out/bin/app
grep -q "const original" zig/app-lifted/src/main.zig && { echo "lifted program still has the fallback" >&2; exit 1; }
if command -v npm >/dev/null 2>&1 && command -v node >/dev/null 2>&1; then
  echo "-- app package --lifted: no fallback in the package"
  "$ZA" app package --lifted --bin tcli --out dist/lifted | tail -1
  test ! -e dist/lifted/original && grep -q '"kind": "none"' dist/lifted/zig-anything.json
  (cd dist/lifted && npm pack --silent >/dev/null)
  mkdir -p "$WORK/inst2" && (cd "$WORK/inst2" && npm init -y >/dev/null && npm install --ignore-scripts --offline --no-audit --no-fund "$WORK"/dist/lifted/tcli-zig-0.1.0.tgz >/dev/null) </dev/null
  "$ZA" app replay -- "$WORK/inst2/node_modules/.bin/tcli" </dev/null | tail -1
  if ZIG_ANYTHING_NATIVE=0 "$WORK/inst2/node_modules/.bin/tcli" upper x </dev/null 2> none.txt; then echo "no build and no original should fail" >&2; exit 1; fi
  grep -q "no original to run" none.txt

  echo "-- app package --original: a Node CLI whose npm package (and its dependency) the package carries"
  G="$WORK/greet" && mkdir -p "$G/orig/bin" "$G/lp" "$G/proj/node_modules" && cd "$G"
  echo '{"name":"lp-local","version":"1.0.0","main":"index.js"}' > lp/package.json
  echo 'module.exports = (s, n) => String(s).padStart(n, ".");' > lp/index.js
  printf '{"name":"greet-orig","version":"1.0.0","bin":{"greet":"bin/greet.js"},"exports":{".":"./bin/greet.js"},"dependencies":{"lp-local":"file:%s"}}\n' "$G/lp" > orig/package.json
  cat > orig/bin/greet.js <<'JSEOF'
#!/usr/bin/env node
const [cmd, ...rest] = process.argv.slice(2);
if (cmd === "shout") console.log(rest.join(" ").toUpperCase() + "!");
else if (cmd === "hello") console.log("hello, " + require("lp-local")(rest[0] || "world", 8));
else { console.error("usage: greet <shout|hello> ..."); process.exit(2); }
JSEOF
  cd proj && ln -s "$G/lp" node_modules/lp-local && cp ../orig/bin/greet.js .
  printf '%s\n' '{"name":"shout","args":["shout","a","b"]}' '{"name":"hello","args":["hello","zig"]}' '{"name":"none","args":[]}' > inputs.jsonl
  "$ZA" app record --inputs inputs.jsonl -- node greet.js | tail -1
  "$ZA" app front-door --no-check -- node greet.js > /dev/null
  cat > zig/app/src/handlers.zig <<'ZEOF'
const std = @import("std");
const app = @import("app.zig");
pub fn shout(ctx: *app.Ctx) !u8 {
    for (ctx.args[2..], 0..) |a, i| {
        if (i > 0) try ctx.out.writeByte(' ');
        for (a) |c| try ctx.out.writeByte(std.ascii.toUpper(c));
    }
    try ctx.out.writeAll("!\n");
    return 0;
}
ZEOF
  "$ZA" app wire --commands shout | tail -1
  "$ZA" app package --original ../orig --bin greet --platforms host,win32-x64 </dev/null | tail -1
  test -f dist/greet-zig/native/win32-x64/greet.exe && test -f dist/greet-zig/original/package/bin/greet.js
  grep -q '"lp-local"' dist/greet-zig/package.json && grep -q '"kind": "npm"' dist/greet-zig/zig-anything.json
  (cd dist/greet-zig && npm pack --silent >/dev/null)
  mkdir -p "$G/inst" && (cd "$G/inst" && npm init -y >/dev/null && npm install --ignore-scripts --offline --no-audit --no-fund "$G/proj/dist/greet-zig/greet-zig-0.1.0.tgz" >/dev/null) </dev/null
  # Only this package's command is linked: the original is not a dependency.
  test "$(readlink "$G/inst/node_modules/.bin/greet")" = "../greet-zig/bin/greet.js"
  test "$("$G/inst/node_modules/.bin/greet" hello you </dev/null)" = "hello, .....you"
  "$ZA" app replay -- "$G/inst/node_modules/.bin/greet" </dev/null | tail -1
  ZIG_ANYTHING_NATIVE=0 "$ZA" app replay -- "$G/inst/node_modules/.bin/greet" </dev/null | tail -1
  cd "$WORK"
fi
echo "-- library front door: every unit's port in one Zig package"
mkdir -p "$WORK/lib" && cd "$WORK/lib"
printf 'def twice(x: int) -> int:\n    return 2 * x\n' > mathy.py
"$ZA" bridge mathy.py >/dev/null
printf 'const zart = @import("zart.zig");\npub fn twice(x: i64) !i64 {\n    return 2 * x;\n}\n' > zig/mathy/src/port.zig
"$ZA" app front-door --library --name lib | tail -1
grep -q 'pub const mathy = @import("mathy");' zig/lib/src/root.zig
echo "e2e front door OK"
