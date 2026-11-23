# zig-anything C driver (Python + ctypes). The codec is prepended when the
# file is written.
#
#   driver original <unit.json>   compile the original with `zig cc`, call it
#   driver port <unit.json>       call the Zig port library ($ZIG_ANYTHING_LIB)
#   driver bench <unit.json> <cases.jsonl> <ms>
#
# Each call runs in a forked child, so a crash is recorded as
# {"crash": "crash:<SIGNAL>"} instead of ending the run.
import ctypes
import json
import os
import signal
import subprocess
import sys
import time

CTYPES = {
    "void": None, "int": ctypes.c_int, "signed": ctypes.c_int, "signed int": ctypes.c_int,
    "unsigned": ctypes.c_uint, "unsigned int": ctypes.c_uint, "short": ctypes.c_short,
    "short int": ctypes.c_short, "unsigned short": ctypes.c_ushort, "long": ctypes.c_long,
    "long int": ctypes.c_long, "unsigned long": ctypes.c_ulong, "long long": ctypes.c_longlong,
    "unsigned long long": ctypes.c_ulonglong, "char": ctypes.c_byte, "signed char": ctypes.c_byte,
    "unsigned char": ctypes.c_ubyte, "int8_t": ctypes.c_int8, "int16_t": ctypes.c_int16,
    "int32_t": ctypes.c_int32, "int64_t": ctypes.c_int64, "uint8_t": ctypes.c_uint8,
    "uint16_t": ctypes.c_uint16, "uint32_t": ctypes.c_uint32, "uint64_t": ctypes.c_uint64,
    "size_t": ctypes.c_size_t, "ssize_t": ctypes.c_ssize_t, "ptrdiff_t": ctypes.c_ssize_t,
    "bool": ctypes.c_bool, "_Bool": ctypes.c_bool, "float": ctypes.c_float, "double": ctypes.c_double,
    "const char *": ctypes.c_char_p, "char const *": ctypes.c_char_p, "char *": ctypes.c_char_p,
}


def _compile_original(unit):
    out_dir = os.path.join("zig-anything", ".cache", unit["name"])
    os.makedirs(out_dir, exist_ok=True)
    ext = ".dylib" if sys.platform == "darwin" else ".so"
    out = os.path.join(out_dir, "original" + ext)
    zig = os.environ.get("ZIG_ANYTHING_ZIG", "zig")
    cmd = [zig, "cc", "-shared", "-fPIC"] + list(unit.get("cflags") or []) + ["-o", out, unit["source"]]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        sys.stderr.write("zig cc failed: %s\n%s" % (" ".join(cmd), r.stderr))
        sys.exit(3)
    return out


def _bind(lib, unit):
    fns = {}
    for f in unit["functions"]:
        fn = getattr(lib, f["name"])
        fn.argtypes = [CTYPES[p.get("ctype") or "int"] for p in f["params"]]
        fn.restype = CTYPES[f.get("creturns") or "int"]
        fns[f["name"]] = (fn, f)
    return fns


def _arg(v, ctype):
    if ctype in ("const char *", "char const *", "char *"):
        return v.encode("utf-8") if isinstance(v, str) else v
    return v


def _result(v, ctype):
    if isinstance(v, bytes):
        try:
            return v.decode("utf-8")
        except UnicodeDecodeError:
            return v
    if ctype in ("float",) and isinstance(v, float):
        return v
    return v


def _call_in_child(fn, info, args):
    r, w = os.pipe()
    pid = os.fork()
    if pid == 0:
        os.close(r)
        try:
            cargs = [_arg(a, p.get("ctype")) for a, p in zip(args, info["params"])]
            if len(cargs) != len(info["params"]):
                raise TypeError("expected %d arguments" % len(info["params"]))
            out = {"ok": _za_enc(_result(fn(*cargs), info.get("creturns")))}
        except Exception as e:  # noqa: BLE001
            out = {"err": {"type": type(e).__name__, "message": str(e)}}
        os.write(w, _za_dumps(out).encode())
        os.close(w)
        os._exit(0)
    os.close(w)
    chunks = []
    while True:
        b = os.read(r, 65536)
        if not b:
            break
        chunks.append(b)
    os.close(r)
    _, status = os.waitpid(pid, 0)
    if os.WIFSIGNALED(status):
        try:
            name = signal.Signals(os.WTERMSIG(status)).name[3:]
        except ValueError:
            name = str(os.WTERMSIG(status))
        return {"crash": "crash:" + name}
    data = b"".join(chunks)
    if not data:
        return {"crash": "crash:exit%d" % os.WEXITSTATUS(status)}
    return json.loads(data)


def _serve(fns, out):
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        req = json.loads(line)
        entry = fns.get(req["fn"])
        if entry is None:
            res = {"err": {"type": "ZartUnknownFunction", "message": req["fn"]}}
        else:
            res = _call_in_child(entry[0], entry[1], [_za_dec(a) for a in req["args"]])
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


def _bench(orig, port, cases_path, min_ms, out):
    cases = {}
    with open(cases_path, encoding="utf-8") as f:
        for line in f:
            c = json.loads(line)
            if not c.get("flaky") and "ok" in c:
                cases.setdefault(c["fn"], []).append([_za_dec(a) for a in c["args"]])
    stats = _native_stats(os.environ.get("ZIG_ANYTHING_LIB", ""))
    rows = []
    for name, arglist in sorted(cases.items()):
        row = {"fn": name, "calls": len(arglist)}
        for side, fns in (("original", orig), ("port", port)):
            fn, info = fns[name]
            prepared = [[_arg(a, p.get("ctype")) for a, p in zip(args, info["params"])] for args in arglist]
            rounds, start = 0, time.perf_counter()
            while True:
                for a in prepared:
                    fn(*a)
                rounds += 1
                elapsed = time.perf_counter() - start
                if elapsed * 1000 >= min_ms:
                    break
            row[side + "_ns"] = int(elapsed * 1e9 / (rounds * max(1, len(prepared))))
            if side == "port" and stats:
                # C ports with export fn use zart's allocator only when they
                # call it; plain C-ABI code often allocates nothing.
                def one_pass(fn=fn, prepared=prepared):
                    for a in prepared:
                        fn(*a)

                row["port_native_allocs"], row["port_native_peak"] = _native_pass(stats, one_pass, len(prepared))
        rows.append(row)
    out.write(json.dumps({"schema": "zig-anything/bench@1", "functions": rows}) + "\n")


def main(argv):
    mode = argv[1]
    unit = json.load(open(argv[2], encoding="utf-8"))
    out = sys.stdout
    if mode == "original":
        _serve(_bind(ctypes.CDLL(os.path.abspath(_compile_original(unit))), unit), out)
    elif mode == "port":
        _serve(_bind(ctypes.CDLL(os.path.abspath(os.environ["ZIG_ANYTHING_LIB"])), unit), out)
    elif mode == "bench":
        orig = _bind(ctypes.CDLL(os.path.abspath(_compile_original(unit))), unit)
        port = _bind(ctypes.CDLL(os.path.abspath(os.environ["ZIG_ANYTHING_LIB"])), unit)
        _bench(orig, port, argv[3], int(argv[4]), out)
    else:
        sys.stderr.write("unknown mode %s\n" % mode)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
