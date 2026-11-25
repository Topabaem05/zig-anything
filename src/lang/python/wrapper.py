
# ---- zig-anything wrapper for unit "__UNIT__". Generated; do not edit.
#
# Calls the Zig port through its C ABI (za_call_into, or za_call with older
# builds). Environment, read when this module is imported (call
# refresh_config() after changing it at run time):
#   ZIG_ANYTHING_MODE=old|shadow|new   default new
#   ZIG_ANYTHING_UNIT___UNITENV__=original   kill switch for this unit
#   ZIG_ANYTHING_STRICT=1              never fall back to the original
#   ZIG_ANYTHING_LIB___UNITENV__=path  use another build of the library
#   ZIG_ANYTHING_SHADOW_LOG=file       shadow mode writes mismatches here
#   ZIG_ANYTHING_FALLBACK_LOG=file     every fallback to the original is logged here
import array as _za_array
import builtins as _za_builtins
import ctypes as _za_ctypes
import operator as _za_operator
import importlib.util as _za_util
import inspect as _za_inspect
import os as _za_os
import sys as _za_sys
import threading as _za_threading

UNIT = "__UNIT__"
FUNCTIONS = __FUNCTIONS__
# name -> [parameter names in port order, how many trailing ones are keyword-only].
SIGNATURES = __SIGNATURES__
# Ported classes -> their methods (za_obj_new / za_obj_call / za_obj_free).
CLASSES = __CLASSES__
# Batch classes: [class name, function, position of the batched parameter].
BATCHES = __BATCHES__
_HERE = _za_os.path.dirname(_za_os.path.abspath(__file__))
_SOURCE = _za_os.path.normpath(_za_os.path.join(_HERE, __SOURCE_REL__))
_LIB_DIR = _za_os.path.normpath(_za_os.path.join(_HERE, __LIB_DIR_REL__))
_LIB_BASE = "__LIB_BASE__"

_lib = None
_call_into = None
_call_id = None
_fetch_tagged = None
# Function index -> argument positions that take a packed $f64/$i64 list
# (za_packed_params; empty for libraries built before it).
_packed = {}
# Function index -> number argument positions (za_packed_scalars): batch
# items for them may go packed.
_scalars = {}
_original_mod = None
_cfg = {}
# _fast[0] is True when calls can go straight to the port: mode "new", no
# kill switch, library loaded.
_fast = [False]
# Function index -> native function object (za_py_function): CPython calls
# it directly, and it converts arguments without JSON.
_native = {}
# Function index -> run function of native batches (za_py_batch_function).
_native_batch = {}
_py_batch_new = None
_py_batch_free = None
# Class proxies: (class, name, class index, JSON-path constructor, JSON-path
# methods). Once the native entry points load, each gets native methods.
_classes = []
# Class index -> native constructor (za_py_obj_new), or None.
_native_new = {}
_native_classes = None
# (namespace, name, function index, Python wrapper): where install() and this
# module bound a ported function. The binding is the native function while
# _fast[0], else the wrapper (modes old and shadow, kill switch).
_bindings = []


def _rebind():
    for ns, name, fid, f in _bindings:
        # Keyword-only parameters need the wrapper's binding on every call.
        nf = _native.get(fid) if _fast[0] and not SIGNATURES[name][1] else None
        ns[name] = nf if nf is not None else f


def refresh_config():
    """Reads the ZIG_ANYTHING_* environment again."""
    env = _za_os.environ
    _cfg["mode"] = env.get("ZIG_ANYTHING_MODE", "new")
    _cfg["off"] = env.get("ZIG_ANYTHING_UNIT___UNITENV__") == "original"
    _cfg["strict"] = env.get("ZIG_ANYTHING_STRICT") == "1"
    _cfg["shadow_log"] = env.get("ZIG_ANYTHING_SHADOW_LOG")
    _cfg["fallback_log"] = env.get("ZIG_ANYTHING_FALLBACK_LOG")
    _cfg["lib"] = env.get("ZIG_ANYTHING_LIB___UNITENV__")
    _fast[0] = _lib is not None and _cfg["mode"] == "new" and not _cfg["off"]
    _rebind()


refresh_config()


def _lib_path():
    if _cfg["lib"]:
        return _cfg["lib"]
    if _za_sys.platform == "darwin":
        return _za_os.path.join(_LIB_DIR, "lib" + _LIB_BASE + ".dylib")
    if _za_sys.platform == "win32":
        return _za_os.path.join(_LIB_DIR, "..", "bin", _LIB_BASE + ".dll")
    return _za_os.path.join(_LIB_DIR, "lib" + _LIB_BASE + ".so")


def _load():
    global _lib, _call_into, _call_id, _fetch_tagged
    if _lib is None:
        c = _za_ctypes
        lib = c.CDLL(_lib_path())
        lib.za_call.argtypes = [c.c_char_p, c.c_size_t, c.c_char_p, c.c_size_t, c.POINTER(c.c_size_t)]
        lib.za_call.restype = c.c_void_p
        lib.za_free.argtypes = [c.c_void_p, c.c_size_t]
        lib.za_free.restype = None
        lib.za_abi_version.restype = c.c_uint32
        if lib.za_abi_version() != 1:
            raise ImportError("zig-anything: unsupported ABI version in " + _lib_path())
        if hasattr(lib, "za_call_into"):
            lib.za_call_into.argtypes = [c.c_char_p, c.c_size_t, c.c_char_p, c.c_size_t, c.c_char_p, c.c_size_t, c.POINTER(c.c_size_t)]
            lib.za_call_into.restype = c.c_int32
            lib.za_fetch.argtypes = [c.c_char_p, c.c_size_t]
            lib.za_fetch.restype = c.c_size_t
            _call_into = lib.za_call_into
        if hasattr(lib, "za_batch_new"):
            lib.za_batch_new.argtypes = [c.c_uint32, c.c_uint32, c.c_char_p, c.c_uint32]
            lib.za_batch_new.restype = c.c_void_p
            lib.za_batch_run.argtypes = [c.c_void_p, c.c_char_p, c.c_uint32, c.c_uint32, c.c_void_p, c.c_uint32]
            lib.za_batch_run.restype = c.c_int32
            lib.za_batch_fetch.argtypes = [c.c_void_p, c.c_void_p, c.c_uint32]
            lib.za_batch_fetch.restype = c.c_uint32
            lib.za_batch_free.argtypes = [c.c_void_p]
            lib.za_batch_free.restype = None
            if hasattr(lib, "za_batch_packed"):
                lib.za_batch_packed.argtypes = [c.c_void_p]
                lib.za_batch_packed.restype = c.c_uint32
        if hasattr(lib, "za_obj_new"):
            lib.za_obj_new.restype = c.c_int32
            lib.za_obj_call.restype = c.c_int32
            lib.za_obj_free.argtypes = [c.c_size_t]
            lib.za_obj_free.restype = None
        if hasattr(lib, "za_call_id") and _same_order(lib):
            # No argtypes: every argument is a 32-bit int, bytes or a pointer
            # object, which ctypes passes without converter calls.
            _call_id = lib.za_call_id
            _fetch_tagged = lib.za_fetch_tagged
            if hasattr(lib, "za_packed_params"):
                lib.za_packed_params.argtypes = [c.c_uint32]
                lib.za_packed_params.restype = c.c_uint32
                for i in range(len(FUNCTIONS)):
                    m = lib.za_packed_params(i)
                    if m:
                        _packed[i] = tuple(j for j in range(32) if m >> j & 1)
            if hasattr(lib, "za_packed_scalars"):
                lib.za_packed_scalars.argtypes = [c.c_uint32]
                lib.za_packed_scalars.restype = c.c_uint32
                for i in range(len(FUNCTIONS)):
                    m = lib.za_packed_scalars(i)
                    if m:
                        _scalars[i] = tuple(j for j in range(32) if m >> j & 1)
        _lib = lib
        if _call_id is not None:
            try:
                _load_native()
            except Exception:  # noqa: BLE001  (the JSON path still works)
                _native.clear()
                _native_new.clear()
        _fast[0] = _cfg["mode"] == "new" and not _cfg["off"]
        _rebind()
    return _lib


# C-API functions for za_py_init, in the order of zart's PyApi table.
_PY_API = ("PyLong_AsLongLongAndOverflow", "PyLong_FromLongLong", "PyLong_FromUnsignedLongLong",
           "PyFloat_AsDouble", "PyFloat_FromDouble", "PyUnicode_AsUTF8AndSize", "PyUnicode_FromStringAndSize",
           "PyBytes_AsStringAndSize", "PyBytes_FromStringAndSize", "PyList_Size", "PyList_GetItem", "PyList_New",
           "PyList_SetItem", "PyTuple_Size", "PyTuple_GetItem", "PyTuple_New", "PyTuple_SetItem", "PyDict_New",
           "PyDict_SetItemString", "PyErr_Clear", "PyErr_NoMemory", "Py_IncRef", "Py_DecRef", "PyObject_Vectorcall",
           "PyCMethod_New", "PyEval_SaveThread", "PyEval_RestoreThread", "PyDescr_NewMethod")


def _type_offset():
    """Byte offset of ob_type in a PyObject (8 normally, more in free-threaded
    builds), found by reading objects whose type is known."""
    c = _za_ctypes
    for off in (8, 16, 24, 32):
        if all(c.c_void_p.from_address(id(o) + off).value == id(type(o)) for o in (1.5, "s", [], (), b"")):
            return off
    return None


def _json_path(fid):
    def call(*args):
        return _call_fast(fid, args)
    return call


def _raise_error(name, message):
    if isinstance(message, bytes):  # the JSON path gives {"$bytes": ...} here
        message = {"$bytes": _za_b64.b64encode(message).decode("ascii")}
    raise _exc_type(name)(message)


def _load_native():
    """Native entry points (za_py_init): CPython objects go straight to the
    port's Zig types. Arguments it cannot convert exactly as JSON would go
    through the JSON path instead, so results and errors stay the same."""
    c = _za_ctypes
    lib = _lib_path()
    plib = c.PyDLL(lib)  # the same library; PyDLL calls keep the GIL
    if not hasattr(plib, "za_py_init"):
        return
    api = c.pythonapi
    if not all(hasattr(api, n) for n in _PY_API):
        return
    off = _type_offset()
    if off is None:
        return
    vals = [c.cast(getattr(api, n), c.c_void_p).value for n in _PY_API]
    vals += [id(int), id(float), id(str), id(bytes), id(list), id(tuple), id(None), id(True), id(False), off]
    table = (c.c_void_p * len(vals))(*vals)
    plib.za_py_init.argtypes = [c.c_void_p, c.c_uint32]
    plib.za_py_init.restype = c.c_uint32
    if plib.za_py_init(table, len(vals)) != 1:
        return
    make = plib.za_py_function
    make.argtypes = [c.c_uint32, c.py_object]
    make.restype = c.py_object
    for i in range(len(FUNCTIONS)):
        if FUNCTIONS[i] in CLASSES:
            continue
        nf = make(i, (_json_path(i), _raise_error, _wrappers[i]))
        if nf is not None:
            _native[i] = nf
    if _classes and hasattr(plib, "za_py_method"):
        _load_native_classes(plib)
    global _py_batch_new, _py_batch_free
    if BATCHES and hasattr(plib, "za_py_batch_new"):
        mk = plib.za_py_batch_function
        mk.argtypes = [c.c_uint32, c.py_object]
        mk.restype = c.py_object
        for _cls, fn, _p in BATCHES:
            i = FUNCTIONS.index(fn)
            _native_batch[i] = mk(i, (_batch_json_path, _raise_error))
        _py_batch_new = plib.za_py_batch_new
        _py_batch_new.argtypes = [c.c_uint32, c.c_uint32, c.py_object]
        _py_batch_new.restype = c.c_size_t
        _py_batch_free = _lib.za_py_batch_free
        _py_batch_free.argtypes = [c.c_size_t]
        _py_batch_free.restype = None


def _slot_offset(cls):
    """Byte offset of the `_h` slot in instances of a class proxy."""
    c = _za_ctypes
    o = object.__new__(cls)
    mark = object()
    o._h = mark
    try:
        for off in range(8, cls.__basicsize__, 8):
            if c.c_void_p.from_address(id(o) + off).value == id(mark):
                return off
        return None
    finally:
        o._h = 0


def _load_native_classes(plib):
    """Native objects (za_py_obj_new, za_py_method, za_py_obj_free): the
    constructor, the methods and __del__ convert Python objects directly.
    Calls they cannot take go to the JSON-path methods, as before."""
    c = _za_ctypes
    off = _slot_offset(_classes[0][0])
    if off is None:
        return
    plib.za_py_obj_init.argtypes = [c.c_size_t]
    plib.za_py_obj_init.restype = c.c_uint32
    plib.za_py_obj_new.argtypes = [c.c_uint32, c.py_object]
    plib.za_py_obj_new.restype = c.py_object
    plib.za_py_method.argtypes = [c.c_uint32, c.c_char_p, c.c_uint32, c.py_object, c.py_object]
    plib.za_py_method.restype = c.py_object
    plib.za_py_obj_free.argtypes = [c.py_object]
    plib.za_py_obj_free.restype = c.py_object
    plib.za_py_obj_init(off)
    global _native_classes
    _native_classes = plib
    for entry in _classes:
        _install_native(entry)


def _install_native(entry):
    cls, name, cid, json_new, json_methods = entry
    plib = _native_classes
    if cid not in _native_new:
        _native_new[cid] = plib.za_py_obj_new(cid, (json_new, _raise_error))
    for m, jm in json_methods.items():
        mb = m.encode()
        d = plib.za_py_method(cid, mb, len(mb), cls, (jm, _raise_error))
        if d is not None:
            setattr(cls, m, d)
    d = plib.za_py_obj_free(cls)
    if d is not None:
        cls.__del__ = d


def _batch_json_path(batch, *args):
    return batch._port_json(args)


def _same_order(lib):
    """True when the library lists the functions in the order of FUNCTIONS."""
    if lib.za_fn_count() != len(FUNCTIONS):
        return False
    buf = _za_ctypes.create_string_buffer(512)
    for i, name in enumerate(FUNCTIONS):
        n = lib.za_fn_name(i, buf, 512)
        if n < 0 or buf.raw[:n] != name.encode():
            return False
    return True


_EXC_CACHE = {}


def _exc_type(name):
    t = getattr(_za_builtins, name, None)
    if isinstance(t, type) and issubclass(t, BaseException):
        return t
    if name not in _EXC_CACHE:
        _EXC_CACHE[name] = type(name, (Exception,), {"__module__": "zig_anything"})
    return _EXC_CACHE[name]


_SAFE = 1 << 53


def _encode_args(args):
    # Fastest path: only finite floats and small ints (repr is valid JSON).
    for a in args:
        t = type(a)
        if t is float:
            if a - a:
                break
        elif t is not int or a > _SAFE or a < -_SAFE:
            break
    else:
        return ("[" + ",".join(map(repr, args)) + "]").encode()
    # Fast path: flat scalars that plain JSON carries exactly.
    for a in args:
        t = type(a)
        if t is float:
            if a - a:  # NaN or infinity
                break
        elif t is int:
            if a > _SAFE or a < -_SAFE:
                break
        elif not (t is str or t is bool or a is None or (t is list and _plain_list(a))):
            break
    else:
        return _za_dumps(args).encode()
    return _za_dumps([_za_enc(a) for a in args]).encode()


_PLAIN_ATOMS = {str, bool, type(None)}
_INTS = {int}
_FLOATS = {float}


def _plain_list(a):
    """True when plain JSON writes list `a` exactly as the codec does: only
    str, bool and None items, only ints within 2^53, or only nonzero finite
    floats (the codec marks -0.0). Checked at C speed, without _za_enc."""
    ts = set(map(type, a))
    if ts <= _PLAIN_ATOMS:
        return True
    if ts == _INTS:
        return -_SAFE <= min(a) and max(a) <= _SAFE
    if ts == _FLOATS:
        return 0.0 not in a and all(map(_za_math.isfinite, a))
    return False


_PACK_MIN = 8
_LITTLE = _za_sys.byteorder == "little"


def _pack(a):
    """(key, bytes) for a list (or tuple) of at least _PACK_MIN items that are
    all floats ("$f64") or all ints within int64 ("$i64"), else None. The
    port gets the same values as through JSON, without per-item text."""
    if type(a) is not list and type(a) is not tuple:
        return None
    n = len(a)
    if n < _PACK_MIN:
        return None
    # Exact types: bool (an int subclass) and other subclasses go as JSON.
    t = type(a[0])
    if t is float:
        code, key = "d", "$f64"
    elif t is int:
        code, key = "q", "$i64"
    else:
        return None
    if _za_operator.countOf(map(type, a), t) != n:
        return None
    try:
        arr = _za_array.array(code, a)
    except OverflowError:
        return None
    if not _LITTLE:
        arr.byteswap()
    return key, arr.tobytes()


def _encode_packed(args, pos):
    """Like _encode_args, with packed lists in the positions `pos`: the JSON
    holds {"$f64"|"$i64": [offset, count]} and the raw values follow it after
    a NUL byte (JSON text never contains one)."""
    parts = None
    n = len(args)
    for i in pos:
        if i < n:
            p = _pack(args[i])
            if p is not None:
                if parts is None:
                    parts = [None] * n
                parts[i] = p
    if parts is None:
        return _encode_args(args)
    head, tail, off = [], [], 0
    for p, a in zip(parts, args):
        if p is None:
            head.append(_encode_args((a,))[1:-1])
        else:
            key, raw = p
            head.append(b'{"%s":[%d,%d]}' % (key.encode(), off, len(raw) // 8))
            tail.append(raw)
            off += len(raw)
    return b"[" + b",".join(head) + b"]\0" + b"".join(tail)


_tls = _za_threading.local()


def _buffers():
    b = getattr(_tls, "b", None)
    if b is None:
        size = _za_ctypes.c_size_t()
        buf = _za_ctypes.create_string_buffer(1 << 16)
        b = _tls.b = [buf, len(buf), size, _za_ctypes.byref(size)]
    return b


_MIN_I32 = -(1 << 31)


def _new_buffer(cap):
    ba = bytearray(cap)
    arr = (_za_ctypes.c_char * cap).from_buffer(ba)
    return [ba, cap, _za_ctypes.c_void_p(_za_ctypes.addressof(arr)), arr]


_FLOAT_MARK = (b".", b"e", b"E")


def _num(x):
    # zart writes floats with a "." or an exponent, ints without.
    for m in _FLOAT_MARK:
        if m in x:
            return float(x)
    return int(x)


def _result(b):
    """Decodes a result body. Plain numbers, strings without escapes,
    booleans, null and tuples of plain numbers skip json.loads."""
    c = b[0] if b else 0
    if 48 <= c <= 57 or c == 45:  # digit or "-"
        return _num(b)
    if c == 34 and 92 not in b:  # '"' and no backslash: no escapes
        return b[1:-1].decode()
    if c == 123 and b.startswith(b'{"$tuple":[') and b.endswith(b"]}"):
        # Anything but plain numbers (strings, nested values, markers) makes
        # int() or float() raise, and the JSON path below takes over.
        try:
            return tuple([float(x) if (b"." in x or b"e" in x or b"E" in x) else int(x) for x in b[11:-2].split(b",")])
        except ValueError:
            pass
    if b == b"true":
        return True
    if b == b"false":
        return False
    if b == b"null":
        return None
    if b'"$' not in b:  # no marker anywhere: _za_dec would change nothing
        return _za_json.loads(b)
    return _za_dec(_za_json.loads(b))


def _call_fast(fid, args):
    pos = _packed.get(fid)
    payload = _encode_packed(args, pos) if pos else _encode_args(args)
    b = getattr(_tls, "f", None)
    if b is None:
        b = _tls.f = _new_buffer(1 << 16)
    r = _call_id(fid, payload, len(payload), b[2], b[1])
    if r < 0:
        if r == _MIN_I32:
            raise MemoryError("zig-anything: za_call_id ran out of memory")
        cap = max(-r, b[1] * 2)
        nb = _new_buffer(cap)
        r = _fetch_tagged(nb[2], cap)
        if cap <= 1 << 24:
            _tls.f = b = nb
        else:
            b = nb
    ba = b[0]
    if ba[0] == 111:  # 'o'
        return _result(bytes(ba[1:r]))
    err = _za_json.loads(ba[1:r])
    raise _exc_type(err["type"])(err["message"])


def _call(nb, args):
    lib = _lib or _load()
    payload = _encode_args(args)
    if _call_into is not None:
        b = _buffers()
        rc = _call_into(nb, len(nb), payload, len(payload), b[0], b[1], b[3])
        n = b[2].value
        if rc == 0:
            data = _za_ctypes.string_at(b[0], n)
        elif rc == 1:
            cap = max(n, b[1] * 2)
            big = _za_ctypes.create_string_buffer(cap)
            lib.za_fetch(big, n)
            data = big.raw[:n]
            if cap <= 1 << 24:
                b[0], b[1] = big, cap
        else:
            raise MemoryError("zig-anything: za_call_into ran out of memory")
    else:
        size = _za_ctypes.c_size_t()
        ptr = lib.za_call(nb, len(nb), payload, len(payload), _za_ctypes.byref(size))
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


# Function index -> this module's Python wrapper: native functions hand it
# calls with keywords or a different argument count (it binds them).
_wrappers = {}


def _call_original(fn, name, args):
    """Calls an original with a full argument list (port order): the
    keyword-only parameters go by name."""
    names, kw = SIGNATURES[name]
    if kw:
        n = len(args) - kw
        return fn(*args[:n], **dict(zip(names[n:], args[n:])))
    return fn(*args)


def _binder(name, original):
    """bind(args, kwargs) -> the full argument list in port order, defaults
    filled in, exactly as the original binds a call. An invalid call raises
    the original's own TypeError."""
    names = SIGNATURES[name][0]
    sig = []

    def bind(args, kwargs):
        fn = original or _original(name)
        if not sig:
            sig.append(_za_inspect.signature(fn))
        try:
            ba = sig[0].bind(*args, **kwargs)
        except TypeError:
            fn(*args, **kwargs)  # raises the original's message
            raise
        ba.apply_defaults()
        a = ba.arguments
        return tuple(a[p] for p in names)

    return bind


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


def _log(path, text):
    if path:
        with open(path, "a", encoding="utf-8") as f:
            f.write(text + "\n")


def _tagged(run):
    """Runs a za_obj_* call that writes a tagged result (as za_call_id) and
    returns its value, or raises its error."""
    b = getattr(_tls, "f", None)
    if b is None:
        b = _tls.f = _new_buffer(1 << 16)
    r = run(b)
    if r < 0:
        if r == _MIN_I32:
            raise MemoryError("zig-anything: the port ran out of memory")
        cap = max(-r, b[1] * 2)
        nb = _new_buffer(cap)
        r = _fetch_tagged(nb[2], cap)
        b = nb
    ba = b[0]
    if ba[0] == 111:  # 'o'
        return _result(bytes(ba[1:r]))
    err = _za_json.loads(ba[1:r])
    raise _exc_type(err["type"])(err["message"])


def _class_proxy(name, original):
    """A class with the original's methods whose objects live in the Zig
    port. In mode old or shadow, with the kill switch, or when the port
    cannot load (and not strict), constructing it gives an object of the
    original class instead."""
    cid = FUNCTIONS.index(name)
    n = len(SIGNATURES[name][0])
    kwonly = SIGNATURES[name][1]
    bind = _binder(name, original)

    def new(cls, *args, **kwargs):
        nn = _native_new.get(cid)
        if nn is not None and _fast[0] and not kwargs and not kwonly and len(args) == n:
            obj = object.__new__(cls)
            obj._h = nn(*args)
            return obj
        orig = original or _original(name)
        if _cfg["mode"] != "new" or _cfg["off"]:
            return orig(*args, **kwargs)
        try:
            lib = _lib or _load()
            if not hasattr(lib, "za_obj_new") or _call_id is None:
                raise ImportError("zig-anything: the library has no object entry points (rebuild it)")
        except Exception as e:  # noqa: BLE001
            if _cfg["strict"]:
                raise
            _log(_cfg["fallback_log"], "%s.%s load: %s" % (UNIT, name, e))
            return orig(*args, **kwargs)
        if kwargs or kwonly or len(args) != n:
            args = bind(args, kwargs)
        obj = object.__new__(cls)
        nn = _native_new.get(cid)
        obj._h = nn(*args) if nn is not None else json_new(*args)
        return obj

    def json_new(*args):
        payload = _encode_args(args)
        return int(_tagged(lambda b: _lib.za_obj_new(cid, payload, len(payload), b[2], b[1])))

    def free(self):
        h = getattr(self, "_h", 0)
        if h and _lib is not None:
            self._h = 0
            _lib.za_obj_free(h)

    ns = {"__new__": new, "__del__": free, "__slots__": ("_h",), "__module__": __name__}
    json_methods = {}
    for m in CLASSES[name]:
        mb = m.encode()

        def method(self, *args, _m=mb):
            payload = _encode_args(args)
            return _tagged(lambda b: _lib.za_obj_call(_za_ctypes.c_size_t(self._h), _m, len(_m), payload, len(payload), b[2], b[1]))

        method.__name__ = method.__qualname__ = m
        ns[m] = json_methods[m] = method
    cls = type(name, (), ns)
    entry = (cls, name, cid, json_new, json_methods)
    _classes.append(entry)
    if _native_classes is not None:
        _install_native(entry)
    return cls


def _make(name, original):
    if name in CLASSES:
        return _class_proxy(name, original)
    nb = name.encode()
    fid = FUNCTIONS.index(name)
    n = len(SIGNATURES[name][0])
    kwonly = SIGNATURES[name][1]
    bind = _binder(name, original)

    def port(args):
        nf = _native.get(fid)
        if nf is not None:
            return nf(*args)
        if _call_id is not None:
            return _call_fast(fid, args)
        return _call(nb, args)

    def orig(*args):
        return _call_original(original or _original(name), name, args)

    def slow(args):
        if _cfg["mode"] == "old" or _cfg["off"]:
            return orig(*args)
        try:
            _load()
        except Exception as e:  # noqa: BLE001
            if _cfg["strict"]:
                raise
            _log(_cfg["fallback_log"], "%s.%s load: %s" % (UNIT, name, e))
            return orig(*args)
        if _cfg["mode"] == "shadow":
            try:
                want = ("ok", _za_enc(orig(*args)))
            except Exception as e:  # noqa: BLE001
                want = ("err", type(e).__name__, e)
            try:
                got = ("ok", _za_enc(port(args)))
            except Exception as e:  # noqa: BLE001
                got = ("err", type(e).__name__, None)
            if want[:2] != got[:2]:
                _log(_cfg["shadow_log"], _za_dumps({"unit": UNIT, "fn": name, "args": _za_enc(list(args)),
                                                     "original": list(want[:2]), "port": list(got[:2])}))
            if want[0] == "err":
                raise want[2]
            return _za_dec(want[1])
        return port(args)

    def f(*args, **kwargs):
        if kwargs or kwonly or len(args) != n:
            args = bind(args, kwargs)
        if _fast[0]:
            return port(args)
        return slow(args)

    f.__name__ = name
    f.__qualname__ = name
    f.__wrapped__ = original
    _wrappers.setdefault(fid, f)
    return f


class _ZaBatch:
    """Keeps `items` in the Zig port. `run(*args)` calls the function over
    every item, with the item in the batched position and `args` around it,
    on up to `threads` threads (0: one per CPU), and returns the list of
    results. `run_array(*args)` returns number results as an array.array
    ('q' or 'd') without making an int or float object per item. The first
    failing item raises its error, as a loop would. Runs of one batch
    object take turns. release_gil: True lets other Python threads run
    during a run (taking the GIL back can then wait for a busy thread's
    switch interval), False never does, None does for runs estimated at
    5 ms or more.
    Without the port (mode old, kill switch, no library) it runs the
    original in a loop."""

    _fn = None
    _param = 0

    def __init__(self, items, threads=0, release_gil=None):
        self.items = list(items)
        self.threads = threads
        self._gil = 0 if release_gil is None else (_GIL_ON if release_gil else _GIL_OFF)
        self._h = None
        self._nh = 0
        # The port keeps one run's memory per batch: runs take turns. The
        # GIL does not order them (long runs release it).
        self._turn = _za_threading.Lock()
        self._lib = None
        if _cfg["mode"] == "old" or _cfg["off"]:
            return
        try:
            lib = _lib or _load()
            if _call_id is None or not hasattr(lib, "za_batch_new"):
                raise ImportError("zig-anything: the library has no batch entry points (rebuild it)")
        except Exception as e:  # noqa: BLE001
            if _cfg["strict"]:
                raise
            _log(_cfg["fallback_log"], "%s.%s batch load: %s" % (UNIT, self._fn, e))
            return
        self._lib = lib
        fid = FUNCTIONS.index(self._fn)
        run = _native_batch.get(fid)
        if run is not None:
            # Items decoded once into the port's types; text items stay
            # borrowed from self.items, which this object keeps.
            self._nh = _py_batch_new(fid, self._param, self.items)
            if self._nh:
                self._nrun = run
                return
        self._json_handle()

    def _json_handle(self):
        lib = self._lib
        fid = FUNCTIONS.index(self._fn)
        p = _pack(self.items) if self._param in _scalars.get(fid, ()) else None
        if p is not None:
            # Packed items: the head names them, the values follow the NUL.
            key, raw = p
            payload = b'{"%s":[0,%d]}\0' % (key.encode(), len(raw) // 8) + raw
        elif _plain_list(self.items):
            payload = _za_dumps(self.items).encode()
        else:
            payload = _za_dumps([_za_enc(x) for x in self.items]).encode()
        h = lib.za_batch_new(fid, self._param, payload, len(payload))
        if not h:
            raise MemoryError("zig-anything: za_batch_new failed")
        self._h, self._lib = h, lib
        if hasattr(lib, "za_batch_packed"):
            lib.za_batch_packed(h)  # number results come back packed

    def __len__(self):
        return len(self.items)

    def _loop(self, args):
        f = _original(self._fn)
        p = self._param
        before, after = args[:p], args[p:]
        if SIGNATURES[self._fn][1]:
            return [_call_original(f, self._fn, (*before, x, *after)) for x in self.items]
        return [f(*before, x, *after) for x in self.items]

    def _port(self, args):
        if self._nh:
            with self._turn:
                return self._nrun(self._nh, self.threads | self._gil, self, *args)
        with self._turn:
            return self._port_json(args)

    def _port_json(self, args, packed=False):
        """The JSON batch. Call it holding self._turn. packed: number
        results as (typecode, little-endian bytes) instead of a list."""
        if self._h is None:
            self._json_handle()
        lib = self._lib
        payload = _encode_args(args)
        b = getattr(_tls, "f", None)
        if b is None:
            b = _tls.f = _new_buffer(1 << 16)
        r = lib.za_batch_run(self._h, payload, len(payload), self.threads, b[2], b[1])
        if r < 0:
            if r == _MIN_I32:
                raise MemoryError("zig-anything: za_batch_run ran out of memory")
            cap = max(-r, b[1] * 2)
            nb = _new_buffer(cap)
            r = lib.za_batch_fetch(self._h, nb[2], cap)
            if cap <= 1 << 24:
                _tls.f = nb
            b = nb
        ba = b[0]
        tag = ba[0]
        if tag == 113 or tag == 100:  # 'q' / 'd': packed int64 / float64 results
            code = "q" if tag == 113 else "d"
            if packed:
                return code, bytes(ba[1:r])
            if _LITTLE:
                return memoryview(ba)[1:r].cast(code).tolist()
            arr = _za_array.array(code, bytes(ba[1:r]))
            arr.byteswap()
            return arr.tolist()
        body = bytes(ba[1:r])
        v = _za_json.loads(body)
        if tag == 111:  # 'o'
            return v if b'"$' not in body else _za_dec(v)
        raise _exc_type(v["type"])(v["message"])

    def run(self, *args):
        if self._nh and _fast[0]:
            with self._turn:
                return self._nrun(self._nh, self.threads | self._gil, self, *args)
        if self._h is None and not self._nh:
            return self._loop(args)
        if _cfg["mode"] == "shadow":
            try:
                want = ("ok", _za_enc(self._loop(args)))
            except Exception as e:  # noqa: BLE001
                want = ("err", type(e).__name__, e)
            try:
                got = ("ok", _za_enc(self._port(args)))
            except Exception as e:  # noqa: BLE001
                got = ("err", type(e).__name__, None)
            if want[:2] != got[:2]:
                _log(_cfg["shadow_log"], _za_dumps({"unit": UNIT, "batch": self._fn, "args": _za_enc(list(args)),
                                                     "original": list(want[:2]), "port": list(got[:2])}))
            if want[0] == "err":
                raise want[2]
            return _za_dec(want[1])
        return self._port(args)

    def run_array(self, *args):
        """Like run, but number results come back as an array.array: 'q'
        for integers, 'd' when any result is a float. TypeError when a
        result is not a number."""
        if self._nh and _fast[0]:
            with self._turn:
                r = self._nrun(self._nh, self.threads | self._gil | _BUFFER, self, *args)
            if type(r) is bytes:
                a = _za_array.array(chr(r[0]))
                a.frombytes(memoryview(r)[1:])
                return a
            return _as_array(r)
        if self._h is not None and not self._nh and _cfg["mode"] != "shadow":
            with self._turn:
                r = self._port_json(args, packed=True)
            if type(r) is tuple:
                a = _za_array.array(r[0])
                a.frombytes(r[1])
                if not _LITTLE:
                    a.byteswap()
                return a
            return _as_array(r)
        return _as_array(self.run(*args))

    def close(self):
        if self._nh:
            _py_batch_free(self._nh)
            self._nh = 0
        if self._h is not None:
            self._lib.za_batch_free(self._h)
            self._h = None

    def __del__(self):
        try:
            self.close()
        except Exception:  # noqa: BLE001
            pass

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()


# Bits of `threads` for the native batch: number results as bytes
# (run_array), release_gil True, release_gil False.
_BUFFER = 1 << 32
_GIL_ON = 1 << 33
_GIL_OFF = 1 << 34


def _as_array(results):
    """Number results as an array.array ('d' when any is a float)."""
    code = "q"
    for x in results:
        t = type(x)
        if t is float:
            code = "d"
        elif t is not int:
            raise TypeError("run_array: a result is %s, not a number" % t.__name__)
    try:
        return _za_array.array(code, results)
    except OverflowError:
        return _za_array.array("Q", results)


def _batch_class(cls_name, fn, param):
    return type(cls_name, (_ZaBatch,), {"_fn": fn, "_param": param, "__module__": __name__,
                                        "__doc__": "Batch of %s over its parameter %d." % (fn, param)})


def install(namespace):
    """Rebinds the ported functions in `namespace` (an original module's
    globals) and adds the batch classes."""
    for name in FUNCTIONS:
        if name in namespace:
            _bindings.append((namespace, name, FUNCTIONS.index(name), _make(name, namespace[name])))
    _rebind()
    for cls_name, _fn, _p in BATCHES:
        namespace[cls_name] = globals()[cls_name]


for _za_name in FUNCTIONS:
    _bindings.append((globals(), _za_name, FUNCTIONS.index(_za_name), _make(_za_name, None)))
_rebind()
# Mode new: load the port now, so callers get the native functions from
# the start. A failure here is retried (and logged) at the first call.
if _cfg["mode"] == "new" and not _cfg["off"]:
    try:
        _load()
    except Exception:  # noqa: BLE001
        pass
for _za_b in BATCHES:
    globals()[_za_b[0]] = _batch_class(*_za_b)
