#!/bin/sh
# End-to-end check of HTTP mode: record a Python server, replay a Zig server.
# Usage: tests/e2e_http.sh <zig-anything>   (needs zig and python3)
set -eu
ZA=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
ROOT=$(pwd)
ZIG=${ZIG:-zig}
PY=${PYTHON:-python3}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"
R="$ROOT/tests/fixtures/thttp"
PORT=$((20000 + $$ % 20000))

cp "$R/server.py" .
"$ZIG" build-exe "$R/server.zig" -OReleaseSafe -femit-bin=server_zig
sed 's/@divFloor(a, b)/@divTrunc(a, b)/' "$R/server.zig" > server_bug.zig
"$ZIG" build-exe server_bug.zig -OReleaseSafe -femit-bin=server_bug

"$ZA" app record --http "$PORT" --inputs "$R/inputs.jsonl" --timeout 15 -- "$PY" server.py
grep -q '{{timestamp}}' zig-anything/app-cases/now/stdout
"$ZA" app replay -- "$PY" server.py
"$ZA" app replay -- ./server_zig
if "$ZA" app replay --json -- ./server_bug > bug.json; then echo "the buggy server should fail" >&2; exit 1; fi
$PY - bug.json <<'PYEOF'
import json, sys
r = json.load(open(sys.argv[1]))
bad = sorted(c["name"] for c in r["cases"] if not c["pass"])
assert bad == ["div-neg"], bad
print("buggy server fails exactly:", bad)
PYEOF
echo "-- HTTP front door: wired routes in Zig, the rest forwarded; lift"
mkdir -p "$WORK/fd" && cd "$WORK/fd"
cp "$ROOT/tests/fixtures/httpfd/srv.py" "$ROOT/tests/fixtures/httpfd/inputs.jsonl" .
"$ZA" app record --http 18534 --inputs inputs.jsonl -- python3 srv.py | tail -1
"$ZA" app front-door -- python3 srv.py | tail -1 | grep -q "4/4 match, 4 fallbacks (100%)"
grep -q 'pub fn @"GET /square"' zig/app/src/handlers.zig
cp "$ROOT/tests/fixtures/httpfd/handlers.zig" zig/app/src/handlers.zig
"$ZA" app wire --routes "GET /health" --routes "GET /square" | tail -1 | grep -q "4/4 match, 2 fallbacks (50%)"
"$ZA" app wire --routes "GET /nope" --routes "POST /echo" | tail -1 | grep -q "4/4 match, 0 fallbacks (0%)"
"$ZA" app lift | tail -1
"$ZA" app replay -- ./zig/app-lifted/zig-out/bin/app | tail -1
sleep 1
! pgrep -f "python3 srv.py" >/dev/null
cd "$WORK"
echo "e2e http OK"
