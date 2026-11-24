#!/bin/sh
# End-to-end check of side-effect recording: a CLI that mails and posts a
# webhook; a rewrite that mails twice must fail on effects only.
# Usage: tests/e2e_effects.sh <zig-anything>   (needs python3)
set -eu
ZA=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
ROOT=$(pwd)
PY=${PYTHON:-python3}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"
expect_fail() { if "$@" >"$WORK/out.txt" 2>&1; then cat "$WORK/out.txt"; echo "expected failure: $*" >&2; exit 1; fi; }

cp "$ROOT/tests/fixtures/signup/signup.py" "$ROOT/tests/fixtures/signup/inputs.jsonl" .
expect_fail "$ZA" app record --effects ftp --inputs inputs.jsonl -- $PY signup.py
"$ZA" app record --effects smtp,http --inputs inputs.jsonl -- $PY signup.py
grep -q '"effects": \[' zig-anything/app.json
grep -q '^to: <ada@example.com>$' zig-anything/app-cases/signup-ada/effects
grep -q '^Subject: Welcome, ada$' zig-anything/app-cases/signup-ada/effects
grep -q '^POST /events$' zig-anything/app-cases/signup-ada/effects
grep -q '{"event": "signup", "user": "ada"}' zig-anything/app-cases/signup-ada/effects
test ! -s zig-anything/app-cases/count/effects
echo "-- the original replays clean"
"$ZA" app replay -- $PY signup.py
echo "-- a rewrite that mails twice fails on effects, and only on the signup cases"
sed 's/^MAILS = 1/MAILS = 2/' signup.py > signup_twice.py
expect_fail "$ZA" app replay --json -- $PY signup_twice.py
$PY - "$WORK/out.txt" <<'PYEOF'
import json, sys
r = json.loads(open(sys.argv[1]).read().strip().split("\n")[-1])
bad = sorted(c["name"] for c in r["cases"] if not c["pass"])
assert bad == ["signup-ada", "signup-bob"], bad
for c in r["cases"]:
    if c["pass"]:
        continue
    whats = [d["what"] for d in c["diffs"]]
    assert whats[0] == "effects:count" and set(whats) <= {"effects:count", "effects"}, whats
    assert c["diffs"][0]["expected"] == "smtp 1, http 1" and c["diffs"][0]["actual"] == "smtp 2, http 1", c["diffs"][0]
print("caught: second email in", bad)
PYEOF
echo "-- a rewrite that posts a different webhook body fails on effects"
sed 's/"event": "signup"/"event": "register"/' signup.py > signup_hook.py
expect_fail "$ZA" app replay -- $PY signup_hook.py
grep -q "effects" "$WORK/out.txt"
echo "-- HTTP mode: a server that mails per request"
mkdir srv && cd srv
cp "$ROOT/tests/fixtures/signup/server.py" "$ROOT/tests/fixtures/signup/http_inputs.jsonl" .
PORT=$($PY -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
"$ZA" app record --http "$PORT" --effects smtp --inputs http_inputs.jsonl -- $PY server.py
grep -q '^to: <cy@example.com>$' zig-anything/app-cases/signup-cy/effects
test ! -s zig-anything/app-cases/health/effects
"$ZA" app replay -- $PY server.py
sed 's/^MAILS = 1/MAILS = 2/' server.py > server_twice.py
expect_fail "$ZA" app replay -- $PY server_twice.py
grep -q "effects" "$WORK/out.txt"
cd ..
echo "e2e effects OK"
