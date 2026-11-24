# ---- zig-anything test tracer for Python. Generated; do not edit.
# Python imports this file at start-up because zig-anything put its folder
# first on PYTHONPATH while it runs your test command. When the unit's source
# file is imported, its ported functions are wrapped; each call appends
# {"fn":..,"args":[..]} to $ZIG_ANYTHING_TRACE_OUT. Calls whose arguments
# have no exact codec form are skipped.
import importlib._bootstrap_external as _za_be
import inspect as _za_inspect
import os as _za_os

_ZA_TARGET = _za_os.path.realpath(_za_os.environ.get("ZIG_ANYTHING_TRACE_SOURCE", ""))
_ZA_FUNCS = set(filter(None, _za_os.environ.get("ZIG_ANYTHING_TRACE_FUNCS", "").split(",")))
_ZA_OUT = _za_os.environ.get("ZIG_ANYTHING_TRACE_OUT", "")
_ZA_SEEN = set()


def _za_has_repr(v):
    if isinstance(v, dict):
        return "$repr" in v or any(_za_has_repr(x) for x in v.values())
    if isinstance(v, list):
        return any(_za_has_repr(x) for x in v)
    return False


def _za_traced(name, f):
    try:
        sig = _za_inspect.signature(f)
    except (TypeError, ValueError):
        sig = None

    def wrapper(*args, **kwargs):
        try:
            if sig is not None:
                b = sig.bind(*args, **kwargs)
                b.apply_defaults()
                vals = list(b.arguments.values())
            else:
                vals = list(args)
            enc = [_za_enc(v) for v in vals]
            if not _za_has_repr(enc):
                line = _za_dumps({"fn": name, "args": enc})
                if line not in _ZA_SEEN and len(_ZA_SEEN) < 100000:
                    _ZA_SEEN.add(line)
                    with open(_ZA_OUT, "a", encoding="utf-8") as fh:
                        fh.write(line + "\n")
        except Exception:  # noqa: BLE001
            pass
        return f(*args, **kwargs)

    wrapper.__name__ = getattr(f, "__name__", name)
    wrapper.__wrapped__ = f
    return wrapper


_za_orig_exec = _za_be.SourceFileLoader.exec_module


def _za_exec_module(self, module):
    _za_orig_exec(self, module)
    f = getattr(module, "__file__", None)
    if _ZA_OUT and f and _za_os.path.realpath(f) == _ZA_TARGET:
        for n in _ZA_FUNCS:
            fn = module.__dict__.get(n)
            if callable(fn):
                module.__dict__[n] = _za_traced(n, fn)


_za_be.SourceFileLoader.exec_module = _za_exec_module
