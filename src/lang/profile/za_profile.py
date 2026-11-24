# zig-anything profiler for Python. Generated; do not edit.
#   python3 za_profile.py <out.json> <script.py | -m module> [args...]
# Runs the program under cProfile and writes the functions of files under
# the current folder: calls, self and inclusive seconds, and callers.
import os
import sys

# Python put this helper's folder first on sys.path; neither the standard
# library imports below nor the program may see it.
if sys.path and os.path.realpath(sys.path[0]) == os.path.dirname(os.path.realpath(__file__)):
    sys.path.pop(0)

import cProfile  # noqa: E402
import json  # noqa: E402
import pstats  # noqa: E402
import runpy  # noqa: E402
import time  # noqa: E402

out_path = sys.argv[1]
target = sys.argv[2:]
root = os.path.realpath(os.getcwd()) + os.sep
here = os.path.realpath(__file__)


def ours(path):
    if not path or path == "~" or path.startswith("<"):
        return False
    p = os.path.realpath(path)
    return p.startswith(root) and p != here and os.sep + "site-packages" + os.sep not in p and os.sep + ".venv" + os.sep not in p


prof = cProfile.Profile()
start = time.perf_counter()
cpu0 = time.process_time()
code = 0
try:
    if target[0] == "-m":
        sys.argv = target[1:]
        prof.runcall(runpy.run_module, target[1], run_name="__main__", alter_sys=True)
    else:
        sys.argv = target
        sys.path.insert(0, os.path.dirname(os.path.abspath(target[0])))
        prof.runcall(runpy.run_path, target[0], run_name="__main__")
except SystemExit as e:
    code = e.code if isinstance(e.code, int) else (0 if e.code is None else 1)
wall = time.perf_counter() - start
cpu = time.process_time() - cpu0

st = pstats.Stats(prof).stats
funcs, native = [], []
for (file, line, name), (cc, nc, tt, ct, callers) in st.items():
    if ours(file):
        cs = []
        for (cf, cl, cn), (ccc, cnc, ctt, cct) in callers.items():
            cs.append({"name": cn, "file": os.path.realpath(cf) if not cf.startswith("<") else cf, "line": cl, "calls": cnc, "time": cct})
        cs.sort(key=lambda c: -c["time"])
        funcs.append({"name": name, "file": os.path.realpath(file), "line": line, "calls": nc, "self": tt, "incl": ct, "callers": cs[:5]})
    elif file == "~" or name.startswith("<built-in") or name.startswith("<method"):
        native.append({"name": name.strip("<>"), "self": tt, "calls": nc})
native.sort(key=lambda n: -n["self"])
with open(out_path, "w", encoding="utf-8") as f:
    json.dump({"lang": "python", "wall": wall, "cpu": cpu, "exit": code, "functions": funcs, "native": native[:10]}, f)
