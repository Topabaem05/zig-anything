#!/bin/sh
# End-to-end check: record the Python tcli, then replay the Zig port.
# Usage: tests/e2e.sh <zig-anything> <tcli> <tcli-bug>
set -eu
ZA=$1
TCLI=$2
TCLI_BUG=$3
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
PY=${PYTHON:-python3}
INPUTS=tests/fixtures/tcli/inputs.jsonl
ORIG=tests/fixtures/tcli/python/tcli.py

echo "== record the Python original (with traps)"
"$ZA" app record --inputs "$INPUTS" --traps --out "$WORK/rec1" -- "$PY" "$ORIG"

echo "== record again: the recording must be byte-identical"
"$ZA" app record --inputs "$INPUTS" --traps --out "$WORK/rec2" -- "$PY" "$ORIG" >/dev/null
diff -r "$WORK/rec1" "$WORK/rec2"

echo "== the 'now' case must use placeholders, not real values"
grep -q '{{timestamp}}' "$WORK/rec1/app-cases/now/stdout"
grep -q '{{\*}}' "$WORK/rec1/app-cases/now/stdout"

echo "== replay the original against its own recording"
"$ZA" app replay --out "$WORK/rec1" -- "$PY" "$ORIG"

echo "== replay the Zig port"
"$ZA" app replay --out "$WORK/rec1" -- "$TCLI"

echo "== replay the buggy Zig port: must fail on negative floor division only"
set +e
"$ZA" app replay --out "$WORK/rec1" --json -- "$TCLI_BUG" > "$WORK/bug.json"
code=$?
set -e
if [ "$code" -ne 1 ]; then
  echo "expected exit code 1 from the buggy port, got $code" >&2
  exit 1
fi
"$PY" - "$WORK/bug.json" <<'PYEOF'
import json, sys
r = json.load(open(sys.argv[1]))
failed = sorted(c["name"] for c in r["cases"] if not c["pass"])
# Truncating division differs from floor division only when the signs differ:
# -7 // 2 and the trap -7 // " 42 ".
assert failed == ["div-neg", "div-neg_trap2-space"], failed
print("buggy port fails exactly:", failed)
PYEOF
echo "e2e OK"
