
// ---- zig-anything wrapper for unit "__UNIT__". Generated; do not edit.
//
// Runs the Zig port compiled to WebAssembly. Environment (Node), read when the
// module loads (refreshConfig() reads it again):
//   ZIG_ANYTHING_MODE=old|shadow|new      default new
//   ZIG_ANYTHING_UNIT___UNITENV__=original   kill switch for this unit
//   ZIG_ANYTHING_STRICT=1                 never fall back to the original
//   ZIG_ANYTHING_LIB___UNITENV__=path     use another .wasm build
//   ZIG_ANYTHING_SHADOW_LOG / ZIG_ANYTHING_FALLBACK_LOG   log files
//
// Functions exported here call the port only. `install(originals)` (used by
// `zig-anything enable`) returns wrapped functions that also know the
// originals, for old/shadow modes and for fallback.
import { appendFileSync, readFileSync } from "node:fs";

export const UNIT = "__UNIT__";
export const FUNCTIONS = __FUNCTIONS__;
const LIB_DIR = new URL(__LIB_DIR_REL__ + "/", import.meta.url);
const env = (globalThis.process && process.env) || {};
// The ZIG_ANYTHING_* settings, read when the module loads; call
// refreshConfig() after changing them at run time.
let cfg;
export function refreshConfig() {
  cfg = {
    mode: env.ZIG_ANYTHING_MODE || "new",
    off: env.ZIG_ANYTHING_UNIT___UNITENV__ === "original",
    strict: env.ZIG_ANYTHING_STRICT === "1",
    lib: env.ZIG_ANYTHING_LIB___UNITENV__,
    shadowLog: env.ZIG_ANYTHING_SHADOW_LOG,
    fallbackLog: env.ZIG_ANYTHING_FALLBACK_LOG,
  };
}
refreshConfig();

let inst = null;
function load() {
  if (inst) return inst;
  const path = cfg.lib || new URL("__LIB_BASE__.wasm", LIB_DIR);
  const mod = new WebAssembly.Module(readFileSync(path));
  const i = new WebAssembly.Instance(mod, {});
  if (i.exports.za_abi_version() !== 1) throw new Error("zig-anything: unsupported ABI version");
  inst = i.exports;
  return inst;
}

let statsPtr = 0;
/** Native memory counters of the port (za_stats): reset with `true`, read
 *  with no argument. Returns null for builds without za_stats. */
export function __zaStats(reset = false) {
  const x = load();
  if (typeof x.za_stats !== "function") return null;
  if (!statsPtr) statsPtr = x.za_alloc(48);
  if (reset) { x.za_stats_reset(); return null; }
  x.za_stats(statsPtr);
  const v = new DataView(x.memory.buffer, statsPtr, 40);
  const n = (i) => Number(v.getBigUint64(i * 8, true));
  return { calls: n(0), allocs: n(1), bytes: n(2), live: n(3), peak: n(4) };
}

const enc = new TextEncoder();
const dec = new TextDecoder();

function put(x, bytes) {
  const p = x.za_alloc(Math.max(1, bytes.length));
  if (!p) throw new RangeError("zig-anything: out of memory");
  new Uint8Array(x.memory.buffer, p, bytes.length).set(bytes);
  return p;
}

const errorTypes = { Error, TypeError, RangeError, SyntaxError, ReferenceError, EvalError, URIError };
const customErrors = {};
function makeError(type, message) {
  let C = errorTypes[type];
  if (!C) {
    C = customErrors[type] ||= class extends Error {};
    Object.defineProperty(C, "name", { value: type });
  }
  const e = new C(message);
  if (!errorTypes[type]) e.name = type;
  return e;
}

function callByName(x, name, args) {
  const nb = enc.encode(name);
  const ab = enc.encode("[" + args.map(__zaDumps).join(",") + "]");
  const np = put(x, nb), ap = put(x, ab), lp = x.za_alloc(4);
  try {
    const rp = x.za_call(np, nb.length, ap, ab.length, lp);
    if (!rp) throw new RangeError("zig-anything: za_call returned no result");
    const len = new DataView(x.memory.buffer).getUint32(lp, true);
    const text = dec.decode(new Uint8Array(x.memory.buffer, rp, len).slice());
    x.za_free(rp, len);
    const res = JSON.parse(text);
    if ("ok" in res) return __zaDec(res.ok);
    throw makeError(res.err.type, res.err.message);
  } finally {
    x.za_free(np, Math.max(1, nb.length));
    x.za_free(ap, Math.max(1, ab.length));
    x.za_free(lp, 4);
  }
}

// Fast path state: buffers kept in wasm memory and reused for every call,
// and function indexes checked against the module (za_fn_name).
let fast = null;
const FIDS = new Map(FUNCTIONS.map((n, i) => [n, i]));

function fastState(x) {
  if (fast) return fast;
  let ok = typeof x.za_call_id === "function" && x.za_fn_count() === FUNCTIONS.length;
  if (ok) {
    const p = x.za_alloc(512);
    for (let i = 0; ok && i < FUNCTIONS.length; i++) {
      const n = x.za_fn_name(i, p, 512);
      ok = n >= 0 && dec.decode(new Uint8Array(x.memory.buffer, p, n)) === FUNCTIONS[i];
    }
    x.za_free(p, 512);
  }
  fast = { ok, inPtr: 0, inCap: 0, outPtr: 0, outCap: 0 };
  if (ok) {
    fast.inCap = 4096;
    fast.inPtr = x.za_alloc(fast.inCap);
    fast.outCap = 65536;
    fast.outPtr = x.za_alloc(fast.outCap);
  }
  return fast;
}

export function __zaCallPort(name, args) {
  const x = load();
  const f = fastState(x);
  if (!f.ok) return callByName(x, name, args);
  let json = "[";
  for (let i = 0; i < args.length; i++) json += (i ? "," : "") + __zaDumps(args[i]);
  json += "]";
  let w = enc.encodeInto(json, new Uint8Array(x.memory.buffer, f.inPtr, f.inCap));
  if (w.read < json.length) {
    x.za_free(f.inPtr, f.inCap);
    f.inCap = Math.max(f.inCap * 2, json.length * 3);
    f.inPtr = x.za_alloc(f.inCap);
    w = enc.encodeInto(json, new Uint8Array(x.memory.buffer, f.inPtr, f.inCap));
  }
  let n = x.za_call_id(FIDS.get(name), f.inPtr, w.written, f.outPtr, f.outCap);
  if (n < 0) {
    if (n === -2147483648) throw new RangeError("zig-anything: za_call_id ran out of memory");
    x.za_free(f.outPtr, f.outCap);
    f.outCap = Math.max(f.outCap * 2, -n);
    f.outPtr = x.za_alloc(f.outCap);
    n = x.za_fetch_tagged(f.outPtr, f.outCap);
  }
  const out = new Uint8Array(x.memory.buffer, f.outPtr, n);
  const v = JSON.parse(dec.decode(out.subarray(1)));
  if (out[0] === 111) return __zaDec(v);
  throw makeError(v.type, v.message);
}

function log(path, text) {
  if (path) appendFileSync(path, text + "\n");
}

function wrap(name, original) {
  return function (...args) {
    const mode = cfg.mode;
    if (original && (mode === "old" || cfg.off)) return original(...args);
    if (original && !cfg.strict) {
      try { load(); } catch (e) {
        log(cfg.fallbackLog, UNIT + "." + name + " load: " + e.message);
        return original(...args);
      }
    }
    if (original && mode === "shadow") {
      let want, got;
      try { want = ["ok", __zaDumps(original(...args))]; } catch (e) { want = ["err", __zaErrorType(e), e]; }
      try { got = ["ok", __zaDumps(__zaCallPort(name, args))]; } catch (e) { got = ["err", __zaErrorType(e)]; }
      if (want[0] !== got[0] || want[1] !== got[1]) {
        log(cfg.shadowLog, JSON.stringify({ unit: UNIT, fn: name, original: want.slice(0, 2), port: got.slice(0, 2) }));
      }
      if (want[0] === "err") throw want[2];
      return __zaDec(JSON.parse(want[1]));
    }
    return __zaCallPort(name, args);
  };
}

/** Returns {name: wrappedFunction} for the given originals. */
export function install(originals) {
  const out = {};
  for (const name of FUNCTIONS) if (typeof originals[name] === "function") out[name] = wrap(name, originals[name]);
  return out;
}

__EXPORTS__
