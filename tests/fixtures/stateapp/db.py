"""--db-reset / --db-dump helper for the state e2e: `db.py reset` or `db.py dump`."""
import os, sqlite3, sys
path = os.environ["APP_DB"]
if sys.argv[1] == "reset":
    if os.path.exists(path):
        os.remove(path)
    db = sqlite3.connect(path)
    db.execute("create table notes(id integer primary key, text)")
    db.execute("insert into notes(text) values ('seed')")
    db.commit()
else:
    for row in sqlite3.connect(path).execute("select id, text from notes order by id"):
        print(*row)
