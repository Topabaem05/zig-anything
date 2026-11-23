
# ---- zig-anything wrapper for unit "__UNIT__". Generated; do not edit.
#
# Calls the Zig port through its C ABI (za_call). Environment:
#   ZIG_ANYTHING_MODE=old|shadow|new   default new
#   ZIG_ANYTHING_UNIT___UNITENV__=original   kill switch for this unit
#   ZIG_ANYTHING_STRICT=1              never fall back to the original
#   ZIG_ANYTHING_LIB___UNITENV__=path  use another build of the library
#   ZIG_ANYTHING_SHADOW_LOG=file       shadow mode writes mismatches here
#   ZIG_ANYTHING_FALLBACK_LOG=file     every fallback to the original is logged here
import builtins as _za_builtins
import ctypes as _za_ctypes
import importlib.util as _za_util
import os as _za_os
import sys as _za_sys

UNIT = "__UNIT__"
FUNCTIONS = __FUNCTIONS__
_HERE = _za_os.path.dirname(_za_os.path.abspath(__file__))
_SOURCE = _za_os.path.normpath(_za_os.path.join(_HERE, __SOURCE_REL__))
_LIB_DIR = _za_os.path.normpath(_za_os.path.join(_HERE, __LIB_DIR_REL__))
_LIB_BASE = "__LIB_BASE__"

_lib = None
_original_mod = None


def _lib_path():
    p = _za_os.environ.get("ZIG_ANYTHING_LIB___UNITENV__")
    if p:
        return p
    if _za_sys.platform == "darwin":
        return _za_os.path.join(_LIB_DIR, "lib" + _LIB_BASE + ".dylib")
    if _za_sys.platform == "win32":
        return _za_os.path.join(_LIB_DIR, "..", "bin", _LIB_BASE + ".dll")
    return _za_os.path.join(_LIB_DIR, "lib" + _LIB_BASE + ".so")


def _load():
    global _lib
    if _lib is None:
        lib = _za_ctypes.CDLL(_lib_path())
        lib.za_call.argtypes = [_za_ctypes.c_char_p, _za_ctypes.c_size_t, _za_ctypes.c_char_p,
                                _za_ctypes.c_size_t, _za_ctypes.POINTER(_za_ctypes.c_size_t)]
        lib.za_call.restype = _za_ctypes.c_void_p
        lib.za_free.argtypes = [_za_ctypes.c_void_p, _za_ctypes.c_size_t]
        lib.za_free.restype = None
        lib.za_abi_version.restype = _za_ctypes.c_uint32
        if lib.za_abi_version() != 1:
            raise ImportError("zig-anything: unsupported ABI version in " + _lib_path())
        _lib = lib
    return _lib


_EXC_CACHE = {}


def _exc_type(name):
    t = getattr(_za_builtins, name, None)
    if isinstance(t, type) and issubclass(t, BaseException):
        return t
    if name not in _EXC_CACHE:
        _EXC_CACHE[name] = type(name, (Exception,), {"__module__": "zig_anything"})
    return _EXC_CACHE[name]


def _call(name, args):
    lib = _load()
    n = name.encode()
    payload = _za_dumps([_za_enc(a) for a in args]).encode()
    size = _za_ctypes.c_size_t()
    ptr = lib.za_call(n, len(n), payload, len(payload), _za_ctypes.byref(size))
    if not ptr:
        raise MemoryError("zig-anything: za_call returned no result")
    try:
        data = _za_ctypes.string_at(ptr, size.value)
    finally:
        lib.za_free(ptr, size.value)
    res = _za_json.loads(data)
    if "ok" in res:
        return _za_dec(res["ok"])
    err = res["err"]
    raise _exc_type(err["type"])(err["message"])


def _original(name):
    global _original_mod
    if _original_mod is None:
        _za_os.environ["ZIG_ANYTHING_IMPORTING"] = "1"
        try:
            spec = _za_util.spec_from_file_location("_za_original___UNIT__", _SOURCE)
            mod = _za_util.module_from_spec(spec)
            spec.loader.exec_module(mod)
        finally:
            _za_os.environ.pop("ZIG_ANYTHING_IMPORTING", None)
        _original_mod = mod
    return getattr(_original_mod, name)


def _log(var, text):
    path = _za_os.environ.get(var)
    if path:
        with open(path, "a", encoding="utf-8") as f:
            f.write(text + "\n")


def _make(name, original):
    def orig(*args):
        return (original or _original(name))(*args)

    def f(*args):
        mode = _za_os.environ.get("ZIG_ANYTHING_MODE", "new")
        if mode == "old" or _za_os.environ.get("ZIG_ANYTHING_UNIT___UNITENV__") == "original":
            return orig(*args)
        strict = _za_os.environ.get("ZIG_ANYTHING_STRICT") == "1"
        try:
            _load()
        except Exception as e:  # noqa: BLE001
            if strict:
                raise
            _log("ZIG_ANYTHING_FALLBACK_LOG", "%s.%s load: %s" % (UNIT, name, e))
            return orig(*args)
        if mode == "shadow":
            try:
                want = ("ok", _za_enc(orig(*args)))
            except Exception as e:  # noqa: BLE001
                want = ("err", type(e).__name__, e)
            try:
                got = ("ok", _za_enc(_call(name, args)))
            except Exception as e:  # noqa: BLE001
                got = ("err", type(e).__name__, None)
            if want[:2] != got[:2]:
                _log("ZIG_ANYTHING_SHADOW_LOG", _za_dumps({"unit": UNIT, "fn": name, "args": _za_enc(list(args)),
                                                          "original": list(want[:2]), "port": list(got[:2])}))
            if want[0] == "err":
                raise want[2]
            return _za_dec(want[1])
        return _call(name, args)

    f.__name__ = name
    f.__qualname__ = name
    f.__wrapped__ = original
    return f


def install(namespace):
    """Rebinds the ported functions in `namespace` (an original module's globals)."""
    for name in FUNCTIONS:
        if name in namespace:
            namespace[name] = _make(name, namespace[name])


for _za_name in FUNCTIONS:
    globals()[_za_name] = _make(_za_name, None)
