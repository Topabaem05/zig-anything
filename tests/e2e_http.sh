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
echo "e2e http OK"
