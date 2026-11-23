#!/bin/sh
# End-to-end check of unit mode for Go.
# Usage: tests/e2e_unit_go.sh <zig-anything>   (needs go 1.21+, python3 and zig)
set -eu
ZA=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
ROOT=$(pwd)
PY=${PYTHON:-python3}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"
expect_fail() { if "$@" >"$WORK/out.txt" 2>&1; then cat "$WORK/out.txt"; echo "expected failure: $*" >&2; exit 1; fi; }

cp "$ROOT/tests/fixtures/gokit/gokit.go" .
"$ZA" bridge gokit.go
"$ZA" record gokit
grep -q 'runtime error: integer divide by zero' zig-anything/units/gokit/cases.jsonl
grep -q '"type":"error","message":"mean of empty input"' zig-anything/units/gokit/cases.jsonl
expect_fail "$ZA" diff gokit
cp "$ROOT/tests/fixtures/gokit/port.zig" zig/gokit/src/port.zig
"$ZA" diff gokit
"$ZA" gate gokit
echo "-- bench and tune measure the Go port"
"$ZA" bench gokit --min-ms 10
grep -q '"port_native_allocs"' zig-anything/units/gokit/bench.json
grep -q '"original_host_objects"' zig-anything/units/gokit/bench.json
"$ZA" tune gokit --optimize ReleaseSafe --cpu baseline --allocator smp,c --min-ms 5 --repeat 1 >tune.txt
grep -q "best for speed" tune.txt

echo "-- the generated Go wrapper works for a Go caller"
mkdir -p caller
cat > caller/go.mod <<'GOEOF'
module caller

go 1.21

require zigport v0.0.0
GOEOF
echo "replace zigport => $WORK/zig/gokit/go/zigport" >> caller/go.mod
printf 'module zigport\n\ngo 1.21\n' > zig/gokit/go/zigport/go.mod
cat > caller/main.go <<'GOEOF'
package main

import (
	"fmt"

	"zigport"
)

func main() {
	q, r := zigport.DivMod(-7, 2)
	m, err := zigport.Mean(nil)
	fmt.Println(q, r, zigport.Words("a　b c"), zigport.Reverse("héllo"), m, err)
}
GOEOF
(cd caller && GOWORK=off GOFLAGS=-mod=mod go run .) > caller.txt
cat caller.txt
test "$(cat caller.txt)" = "-3 -1 [a b c] olléh 0 mean of empty input"

echo "-- mutation: missing U+2028 in the space set is caught in Words only"
sed 's/0x2028, 0x2029,/0x2029,/' "$ROOT/tests/fixtures/gokit/port.zig" > zig/gokit/src/port.zig
expect_fail "$ZA" diff gokit --json
$PY - "$WORK/out.txt" <<'PYEOF'
import json, sys
r = json.loads(open(sys.argv[1]).read().rstrip("\n").split("\n")[-1])
bad = sorted({m["func"] for m in r["mismatches"]})
assert bad == ["Words"], bad
print("mutation caught in", bad)
PYEOF
echo "e2e unit go OK"
