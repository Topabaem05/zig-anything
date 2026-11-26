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
# The same cases with every call on JSON (no za_call_v).
ZIG_ANYTHING_TYPED=0 "$ZA" diff gokit | tail -1
"$ZA" gate gokit
echo "-- bench and tune measure the Go port"
"$ZA" bench gokit --min-ms 10
grep -q '"port_native_allocs"' zig-anything/units/gokit/bench.json
grep -q '"original_host_objects"' zig-anything/units/gokit/bench.json
"$ZA" tune gokit --optimize ReleaseSafe --cpu baseline --allocator smp,c --min-ms 5 --repeat 1 >tune.txt
grep -q "best for speed" tune.txt

echo "-- structs: Go struct parameters and results are records"
mkdir geo && cd geo
cp "$ROOT/tests/fixtures/gogeo/geo.go" .
"$ZA" bridge geo.go > bridge.txt
grep -q "Area(b: {Name: str, Min: {X: float, Y: float}, Max: {X: float, Y: float}}) -> float" bridge.txt
"$ZA" record geo
grep -q '"type":"error","message":"inverted box ' zig-anything/units/geo/cases.jsonl
expect_fail "$ZA" diff geo
cp "$ROOT/tests/fixtures/gogeo/port.zig" zig/geo/src/port.zig
"$ZA" diff geo
"$ZA" gate geo
grep -q "^type Point struct" zig/geo/go/zigport/zigport.go
mkdir -p caller
printf 'module caller\n\ngo 1.21\n\nrequire zigport v0.0.0\nreplace zigport => %s/zig/geo/go/zigport\n' "$PWD" > caller/go.mod
printf 'module zigport\n\ngo 1.21\n' > zig/geo/go/zigport/go.mod
cat > caller/main.go <<'GOEOF'
package main

import (
	"fmt"

	"zigport"
)

func main() {
	m := zigport.Mid(zigport.Point{X: 0, Y: 0}, zigport.Point{X: 2, Y: 4})
	_, err := zigport.Area(zigport.Box{Name: "b", Min: zigport.Point{X: 1, Y: 1}, Max: zigport.Point{X: 0, Y: 0}})
	fmt.Println(m.X, m.Y, zigport.Dist(zigport.Point{}, zigport.Point{X: 3, Y: 4}), err)
}
GOEOF
test "$(cd caller && GOWORK=off GOFLAGS=-mod=mod go run .)" = "1 2 5 inverted box b"
cd ..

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

echo "-- typed calls (za_call_v) and JSON calls give the same answers, edge cases included"
mkdir -p edge
printf 'module edge\n\ngo 1.21\n\nrequire zigport v0.0.0\nreplace zigport => %s/zig/gokit/go/zigport\n' "$WORK" > edge/go.mod
cat > edge/main.go <<'GOEOF'
package main

import (
	"fmt"
	"math"

	"zigport"
)

func try(name string, f func() any) {
	defer func() {
		if r := recover(); r != nil {
			fmt.Printf("%s panic %v\n", name, r)
		}
	}()
	fmt.Printf("%s %#v\n", name, f())
}

func main() {
	try("clamp", func() any { return zigport.Clamp(5, 1, 10) })
	try("clamp-big", func() any { return zigport.Clamp(1<<60, -(1 << 62), 1<<62) })
	try("clamp-bad", func() any { return zigport.Clamp(1, 2, 0) })
	try("divmod", func() any { q, r := zigport.DivMod(-7, 2); return [2]int{q, r} })
	try("divmod0", func() any { q, r := zigport.DivMod(1, 0); return [2]int{q, r} })
	try("words", func() any { return zigport.Words("a\u3000b  c") })
	try("words-empty", func() any { return zigport.Words("") })
	try("reverse", func() any { return zigport.Reverse("héllo") })
	try("reverse-bad-utf8", func() any { return zigport.Reverse("a\xffb") })
	try("mean", func() any { m, err := zigport.Mean([]float64{1, 2, math.Inf(1)}); return fmt.Sprint(m, err) })
	try("mean-nan", func() any { m, err := zigport.Mean([]float64{math.NaN()}); return fmt.Sprint(m, err) })
	try("mean-nil", func() any { m, err := zigport.Mean(nil); return fmt.Sprint(m, err) })
}
GOEOF
(cd edge && GOWORK=off GOFLAGS=-mod=mod go run .) > typed.txt
(cd edge && ZIG_ANYTHING_TYPED=0 GOWORK=off GOFLAGS=-mod=mod go run .) > json.txt
cat typed.txt
cmp typed.txt json.txt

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
echo "-- shadow: a zigshadow package with the original's API; mismatches logged"
mkdir -p "$WORK/goshadow" && cd "$WORK/goshadow"
printf 'module app\n\ngo 1.21\n' > go.mod
cp "$ROOT/tests/fixtures/gokit/gokit.go" .
"$ZA" bridge gokit.go >/dev/null
cp "$ROOT/tests/fixtures/gokit/port.zig" zig/gokit/src/port.zig
"$ZA" record gokit >/dev/null
sed -i.bak 's/    return @max(lo, @min(x, hi));/    return @max(lo, @min(x, hi)) + 1;/' zig/gokit/src/port.zig
"$ZA" build gokit >/dev/null
"$ZA" shadow gokit | tail -1
mkdir -p cmd/caller
cat > cmd/caller/main.go <<'GOEOF'
package main

import (
	"fmt"

	gokit "app/zig/gokit/go/zigshadow"
)

func main() {
	m, err := gokit.Mean([]float64{1, 2, 3})
	fmt.Println(m, err, gokit.Clamp(5, 0, 3), gokit.Reverse("abc"))
	defer func() { fmt.Println("recovered:", recover() != nil) }()
	gokit.Clamp(1, 5, 3)
}
GOEOF
rm -f zig-anything/units/gokit/shadow.log
test "$(GOWORK=off GOFLAGS=-mod=mod go run ./cmd/caller 2>/dev/null)" = "2 <nil> 3 cba
recovered: true"
grep -q '"fn":"Clamp","original":"3","port":"4"' zig-anything/units/gokit/shadow.log
test "$(wc -l < zig-anything/units/gokit/shadow.log | tr -d ' ')" = 1
cd "$WORK"
echo "e2e unit go OK"
