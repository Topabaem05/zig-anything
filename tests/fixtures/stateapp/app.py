import os, sys, sqlite3, struct, urllib.request
cmd = sys.argv[1]
db = sqlite3.connect(os.environ["APP_DB"])
if cmd == "add":
    db.execute("insert into notes(text) values (?)", (sys.argv[2],)); db.commit()
    urllib.request.urlopen(urllib.request.Request(os.environ["HOOK"], data=sys.argv[2].encode(), method="POST")).read()
    print("added")
elif cmd == "list":
    print("\n".join(r[0] for r in db.execute("select text from notes order by id")))
elif cmd == "archive":
    data = open("data/inbox.txt").read()
    open("data/archive.txt", "a").write(data)
    os.remove("data/inbox.txt")
    print(len(data))
elif cmd == "ratio":
    print("ratio", 0.1 + 0.2)
elif cmd == "vec":
    open("v.bin", "wb").write(struct.pack("<3d", 0.1 + 0.2, 1.0, 2.0))
