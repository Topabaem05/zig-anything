# zig-anything Python driver. The codec is prepended when the file is written.
#
#   driver.py analyze <file.py>          print analyze@1 JSON
#   driver.py original <unit.json>       JSONL requests on stdin -> outcomes
#   driver.py port <unit.json>           same, through the generated wrapper
#   driver.py bench <unit.json> <cases.jsonl> <ms>   time original and port
import ast
import ctypes
import importlib.util
import inspect
import io
import json
import os
import sys
import time
import tracemalloc


def _analyze(path):
    src = open(path, encoding="utf-8").read()
    tree = ast.parse(src, filename=path)
    functions, risks = [], []
    module_globals = set()

    def risk(node, kind, detail):
        risks.append({"line": getattr(node, "lineno", 0), "kind": kind, "detail": detail})

    for node in tree.body:
        if isinstance(node, (ast.Assign, ast.AnnAssign)):
            for t in (node.targets if isinstance(node, ast.Assign) else [node.target]):
                if isinstance(t, ast.Name):
                    module_globals.add(t.id)
    def signature(fn, skip_self):
        a = fn.args
        params = []
        positional = a.posonlyargs + a.args
        defaults = [None] * (len(positional) - len(a.defaults)) + list(a.defaults)
        if skip_self:
            positional, defaults = positional[1:], defaults[1:]
        kinds = [None] * len(positional) + ["kw"] * len(a.kwonlyargs)
        for arg, default, kind in zip(positional + a.kwonlyargs, defaults + list(a.kw_defaults), kinds):
            if arg.annotation is not None:
                t = ast.unparse(arg.annotation)
            elif isinstance(default, ast.Constant) and default.value is not None:
                t = {bool: "bool", int: "int", float: "float", str: "str", bytes: "bytes"}.get(type(default.value), "num")
            else:
                t = "num"
            p = {"name": arg.arg, "type": t}
            if kind:
                p["kind"] = kind
            if default is not None:
                p["optional"] = True
            params.append(p)
        return params

    for node in tree.body:
        if isinstance(node, ast.ClassDef) and not node.name.startswith("_"):
            init = next((b for b in node.body if isinstance(b, ast.FunctionDef) and b.name == "__init__"), None)
            methods = []
            for b in node.body:
                if not isinstance(b, ast.FunctionDef) or b.name.startswith("_"):
                    continue
                if b.decorator_list:
                    risk(b, "class", "%s.%s has a decorator (property, staticmethod, ...): kept in Python" % (node.name, b.name))
                    continue
                if any(p.get("kind") == "kw" for p in signature(b, True)) or b.args.vararg or b.args.kwarg:
                    risk(b, "class", "%s.%s takes keyword-only or variable arguments: kept in Python" % (node.name, b.name))
                    continue
                methods.append({"name": b.name, "params": signature(b, True),
                                "returns": ast.unparse(b.returns) if b.returns is not None else "any", "line": b.lineno})
            if node.bases or node.keywords:
                risk(node, "class", "class %s has base classes: only its own methods are ported" % node.name)
            functions.append({"name": node.name, "kind": "class", "params": signature(init, True) if init else [],
                              "methods": methods, "returns": node.name, "line": node.lineno})
            continue
        if isinstance(node, ast.AsyncFunctionDef):
            risk(node, "async", "async def %s cannot be ported as a plain function" % node.name)
            continue
        if not isinstance(node, ast.FunctionDef) or node.name.startswith("_"):
            continue
        a = node.args
        params = []
        positional = a.posonlyargs + a.args
        defaults = [None] * (len(positional) - len(a.defaults)) + list(a.defaults)
        # Keyword-only parameters follow the positional ones in the port.
        kinds = [None] * len(positional) + ["kw"] * len(a.kwonlyargs)
        for arg, default, kind in zip(positional + a.kwonlyargs, defaults + list(a.kw_defaults), kinds):
            if arg.annotation is not None:
                t = ast.unparse(arg.annotation)
            elif isinstance(default, ast.Constant) and default.value is not None:
                t = {bool: "bool", int: "int", float: "float", str: "str", bytes: "bytes"}.get(type(default.value), "num")
            else:
                t = "num"
            p = {"name": arg.arg, "type": t}
            if kind:
                p["kind"] = kind
            if default is not None:
                p["optional"] = True
            params.append(p)
        if a.vararg or a.kwarg:
            risk(node, "signature", "%s takes *args or **kwargs; only the named parameters are recorded" % node.name)
        returns = ast.unparse(node.returns) if node.returns is not None else "any"
        functions.append({"name": node.name, "params": params, "returns": returns, "line": node.lineno})
        for sub in ast.walk(node):
            if isinstance(sub, (ast.Global, ast.Nonlocal)):
                risk(sub, "state", "%s changes outer state (%s)" % (node.name, ", ".join(sub.names)))
            elif isinstance(sub, (ast.Yield, ast.YieldFrom)):
                risk(sub, "generator", "%s is a generator" % node.name)
            elif isinstance(sub, ast.Call) and isinstance(sub.func, ast.Name):
                n = sub.func.id
                if n in ("open", "input", "print"):
                    risk(sub, "io", "%s calls %s()" % (node.name, n))
                elif n in ("eval", "exec", "compile", "__import__"):
                    risk(sub, "dynamic", "%s calls %s()" % (node.name, n))
            elif isinstance(sub, ast.Attribute) and isinstance(sub.value, ast.Name):
                if sub.value.id in ("random", "time", "datetime", "os", "uuid", "secrets"):
                    risk(sub, "nondeterministic", "%s uses %s.%s" % (node.name, sub.value.id, sub.attr))
    print(json.dumps({"schema": "zig-anything/analyze@1", "lang": "python", "source": path,
                      "functions": functions, "risks": risks}, ensure_ascii=False))


def _load_source(unit):
    os.environ["ZIG_ANYTHING_IMPORTING"] = "1"
    try:
        spec = importlib.util.spec_from_file_location("_za_original_" + unit["name"], unit["source"])
        mod = importlib.util.module_from_spec(spec)
        sys.path.insert(0, os.path.dirname(os.path.abspath(unit["source"])))
        spec.loader.exec_module(mod)
        return mod
    finally:
        del os.environ["ZIG_ANYTHING_IMPORTING"]


def _load_wrapper(unit):
    os.environ["ZIG_ANYTHING_MODE"] = "new"
    os.environ["ZIG_ANYTHING_STRICT"] = "1"
    spec = importlib.util.spec_from_file_location("_za_wrapper_" + unit["name"], unit["wrapper"])
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


_PIN_SECONDS = 1700000000.0  # zart.pinned_seconds
_pinned = [False]


def _pin_original(mod):
    """--pin-clock: the original sees a fixed clock, and random starts from
    seed(0) at every call (zart gives the port the same values)."""
    import datetime as _dt
    import random
    import time

    time.time = lambda: _PIN_SECONDS
    time.time_ns = lambda: int(_PIN_SECONDS) * 1000000000
    fixed = _dt.datetime.fromtimestamp(_PIN_SECONDS, _dt.timezone.utc)

    class PinnedDateTime(_dt.datetime):
        @classmethod
        def now(cls, tz=None):
            v = fixed if tz is not None else fixed.replace(tzinfo=None)
            return v.astimezone(tz) if tz is not None else v

        @classmethod
        def utcnow(cls):
            return fixed.replace(tzinfo=None)

        @classmethod
        def today(cls):
            return fixed.replace(tzinfo=None)

    class PinnedDate(_dt.date):
        @classmethod
        def today(cls):
            return fixed.date()

    # `import datetime` and `from datetime import datetime, date` both work.
    for name, v in list(vars(mod).items()):
        if v is _dt:
            proxy = type(_dt)("datetime")
            proxy.__dict__.update(_dt.__dict__)
            proxy.datetime, proxy.date = PinnedDateTime, PinnedDate
            setattr(mod, name, proxy)
        elif v is _dt.datetime:
            setattr(mod, name, PinnedDateTime)
        elif v is _dt.date:
            setattr(mod, name, PinnedDate)
    _pinned[0] = True


def _call(fn, args, kw_names=()):
    """Calls fn with a case's full argument list: the last len(kw_names)
    arguments go by name (keyword-only parameters)."""
    if _pinned[0]:
        import random

        random.seed(0)
    try:
        if kw_names:
            n = len(args) - len(kw_names)
            out = fn(*args[:n], **dict(zip(kw_names, args[n:])))
        else:
            out = fn(*args)
        return {"ok": _za_enc(out)}
    except Exception as e:  # noqa: BLE001 - any exception is a recorded outcome
        return {"err": {"type": type(e).__name__, "message": str(e)}}


def _bind_request(original, params, args, kwargs):
    """--inputs line with "kwargs": the full argument list in the unit's
    parameter order (defaults filled in), as the original binds it."""
    ba = inspect.signature(original).bind(*args, **kwargs)
    ba.apply_defaults()
    return [ba.arguments[p["name"]] for p in params]


def _script(cls, init, calls, kw_names):
    """A class case: construct, then call each method in turn; the outcome is
    the list of each call's outcome, up to the first error."""
    if _pinned[0]:
        import random

        random.seed(0)
    try:
        n = len(init) - len(kw_names)
        obj = cls(*init[:n], **dict(zip(kw_names, init[n:])))
    except Exception as e:  # noqa: BLE001
        return {"err": {"type": type(e).__name__, "message": str(e)}}
    steps = []
    for name, args in calls:
        try:
            steps.append({"ok": _za_enc(getattr(obj, name)(*[_za_dec(a) for a in args]))})
        except Exception as e:  # noqa: BLE001
            steps.append({"err": {"type": type(e).__name__}})
            break
    return {"ok": steps}


def _serve(mod, out, unit, original=None):
    params = {f["name"]: f.get("params", []) for f in unit.get("functions", [])}
    classes = {f["name"] for f in unit.get("functions", []) if f.get("kind") == "class"}
    kw = {name: tuple(p["name"] for p in ps if p.get("kind") == "kw") for name, ps in params.items()}
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        req = json.loads(line)
        fn = getattr(mod, req["fn"], None)
        if fn is None:
            res = {"err": {"type": "ZartUnknownFunction", "message": req["fn"]}}
        elif req["fn"] in classes:
            init, calls = req["args"]
            res = _script(fn, [_za_dec(a) for a in init], calls, kw.get(req["fn"], ()))
        elif "kwargs" in req:
            args = [_za_dec(a) for a in req["args"]]
            kwargs = {k: _za_dec(v) for k, v in req["kwargs"].items()}
            try:
                full = _bind_request(getattr(original or mod, req["fn"]), params.get(req["fn"], []), args, kwargs)
            except TypeError:
                # The call itself is invalid: record the original's own error.
                try:
                    res = {"ok": _za_enc(fn(*args, **kwargs))}
                except Exception as e:  # noqa: BLE001
                    res = {"err": {"type": type(e).__name__, "message": str(e)}}
            else:
                res = dict({"args": [_za_enc(a) for a in full]}, **_call(fn, full, kw.get(req["fn"], ())))
        else:
            res = _call(fn, [_za_dec(a) for a in req["args"]], kw.get(req["fn"], ()))
        sys.stdout = io.StringIO()
        out.write(_za_dumps(res) + "\n")
        out.flush()


class _ZaStats(ctypes.Structure):
    _fields_ = [(n, ctypes.c_uint64) for n in ("calls", "allocs", "bytes", "live", "peak")]


def _native_stats(path):
    """za_stats of the port library (the same handle the wrapper loaded), or None."""
    try:
        lib = ctypes.CDLL(os.path.abspath(path))
        read, reset = lib.za_stats, lib.za_stats_reset
    except (OSError, AttributeError, TypeError):
        return None

    def snap():
        s = _ZaStats()
        read(ctypes.byref(s))
        return s

    return reset, snap


def _native_pass(stats, run, n):
    """Runs one pass and returns (allocations per call, peak bytes above the start)."""
    reset, snap = stats
    reset()
    base = snap().live
    run()
    s = snap()
    return round(s.allocs / max(1, n), 3), max(0, s.peak - base)


def _bench(unit, cases_path, min_ms, out):
    orig = _load_source(unit)
    port = _load_wrapper(unit)
    cases = {}
    with open(cases_path, encoding="utf-8") as f:
        for line in f:
            c = json.loads(line)
            if not c.get("flaky"):
                cases.setdefault(c["fn"], []).append([_za_dec(a) for a in c["args"]])
    stats = _native_stats(os.environ.get("ZIG_ANYTHING_LIB", ""))
    result = []
    for name, arglist in sorted(cases.items()):
        row = {"fn": name, "calls": len(arglist)}
        for side, mod in (("original", orig), ("port", port)):
            fn = getattr(mod, name)
            rounds, start = 0, time.perf_counter()
            while True:
                for a in arglist:
                    try:
                        fn(*a)
                    except Exception:  # noqa: BLE001
                        pass
                rounds += 1
                elapsed = time.perf_counter() - start
                if elapsed * 1000 >= min_ms:
                    break
            row[side + "_ns"] = int(elapsed * 1e9 / (rounds * max(1, len(arglist))))

            def one_pass(fn=fn):
                for a in arglist:
                    try:
                        fn(*a)
                    except Exception:  # noqa: BLE001
                        pass

            # Python heap peak of one pass (tracemalloc does not see the
            # port's native memory; za_stats counts that).
            tracemalloc.start()
            one_pass()
            row[side + "_host_peak"] = tracemalloc.get_traced_memory()[1]
            tracemalloc.stop()
            if side == "port" and stats:
                row["port_native_allocs"], row["port_native_peak"] = _native_pass(stats, one_pass, len(arglist))
        result.append(row)
    out.write(json.dumps({"schema": "zig-anything/bench@1", "functions": result}) + "\n")


def main(argv):
    mode = argv[1]
    if mode == "analyze":
        _analyze(argv[2])
        return 0
    unit = json.load(open(argv[2], encoding="utf-8"))
    # Printing inside the unit (also at import time) must not corrupt the
    # protocol stream on stdout.
    out = sys.stdout
    sys.stdout = io.StringIO()
    if mode == "original":
        mod = _load_source(unit)
        if unit.get("pin_clock"):
            _pin_original(mod)
        _serve(mod, out, unit)
    elif mode == "port":
        mod = _load_wrapper(unit)
        if unit.get("pin_clock"):
            mod._load().za_pin(1)
        _serve(mod, out, unit)
    elif mode == "bench":
        _bench(unit, argv[3], int(argv[4]), out)
    else:
        print("unknown mode " + mode, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
