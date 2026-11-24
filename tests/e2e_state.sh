#!/bin/sh
# App mode state: --fresh files (changed and removed), --db-reset/--db-dump,
# --effect-env, --float-tolerance and --float-file. Usage: e2e_state.sh <zig-anything>
set -eu
ZA=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
ROOT=$(pwd)
PY=${PYTHON:-python3}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cp -R "$ROOT/tests/fixtures/stateapp/." "$WORK/"
cd "$WORK"
export APP_DB="$WORK/app.db"
sed -e 's/0.1 + 0.2/0.3/g' app.py > good.py
sed -e 's/    os.remove("data\/inbox.txt")/    pass/' good.py > bad_rm.py
sed -e 's/    db.execute("insert into notes(text) values (?)", (sys.argv\[2\],)); db.commit()/    pass/' good.py > bad_db.py

echo "== record with files, database, a webhook setting and float tolerance"
"$ZA" app record --inputs inputs.jsonl --env APP_DB --fresh data \
  --db-reset "$PY $WORK/db.py reset" --db-dump "$PY $WORK/db.py dump" \
  --effect-env HOOK=http-url --float-tolerance 1e-9 --float-file v.bin=f64le -- $PY app.py
grep -q "2 hello" zig-anything/app-cases/add/db
grep -q '"data/inbox.txt"' zig-anything/app-cases/archive/case.json
test -s zig-anything/app-cases/add/effects

echo "== replay: the original and a rewrite with rounding differences pass"
"$ZA" app replay -- $PY app.py | tail -1
"$ZA" app replay -- $PY good.py | tail -1

echo "== a rewrite that keeps the file fails on removed files only"
if "$ZA" app replay -- $PY bad_rm.py > out.txt; then cat out.txt; exit 1; fi
grep -q "FAIL archive: files removed" out.txt
grep -q "4/5 cases match" out.txt

echo "== a rewrite that skips the insert fails on the database only"
if "$ZA" app replay -- $PY bad_db.py > out.txt; then cat out.txt; exit 1; fi
grep -q "FAIL add: db" out.txt
grep -q "4/5 cases match" out.txt
echo "e2e state OK"
