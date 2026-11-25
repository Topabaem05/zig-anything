
// ---- zig-anything wrapper for unit "__UNIT__". Generated; do not edit.
//
// Runs the Zig port compiled to WebAssembly. Environment (Node), read when the
// module loads (refreshConfig() reads it again):
//   ZIG_ANYTHING_MODE=old|shadow|new      default new
//   ZIG_ANYTHING_UNIT___UNITENV__=original   kill switch for this unit
//   ZIG_ANYTHING_STRICT=1                 never fall back to the original
//   ZIG_ANYTHING_LIB___UNITENV__=path     use another .wasm build (the Node-API addon stays off)
//   ZIG_ANYTHING_NAPI=0                   use the wasm module even where the addon loads
//   ZIG_ANYTHING_SHADOW_LOG / ZIG_ANYTHING_FALLBACK_LOG   log files
//
// Functions exported here call the port only. `install(originals)` (used by
// `zig-anything enable`) returns wrapped functions that also know the
// originals, for old/shadow modes and for fallback.
import { appendFileSync, readFileSync } from "node:fs";

export const UNIT = "__UNIT__";
export const FUNCTIONS = __FUNCTIONS__;
// Async functions: their wrappers return Promises, as the originals do.
const ASYNC = new Set(__ASYNC__);
// Ported classes and their methods: objects live in the port (za_obj_*).
const CLASSES = __CLASSES__;
// Literal defaults per callable ("f", "Class.new", "Class#m"), as JSON text:
// null for a required parameter, "\u0000" for a default that is not a literal.
const DEFAULTS = __DEFAULTS__;

// `undefined` arguments (omitted ones included) take their literal default,
// as in the original.
function fill(key, args) {
  const defs = DEFAULTS[key];
  if (!defs) return args;
  // Extra arguments are ignored, as JS does.
  let out = args.length > defs.length ? args.slice(0, defs.length) : args;
  for (let i = 0; i < defs.length; i++) {
    if (out[i] !== undefined || defs[i] === null || defs[i] === "\u0000") continue;
    if (out === args) out = args.slice();

    out[i] = JSON.parse(defs[i]);
  }
  return out;
}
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

// For `zig-anything shadow`: this module's mode, without touching the environment.
export function __zaSetMode(mode, shadowLog) {
  cfg.mode = mode;
  if (shadowLog) cfg.shadowLog = shadowLog;
}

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

/** Pins the port's clock and random numbers (zart), for `diff` of units
 *  recorded with --pin-clock. */
export function __zaPin(on) {
  const x = load();
  if (typeof x.za_pin === "function") x.za_pin(on ? 1 : 0);
  const n = loadNapi();
  if (n) n.__pin(!!on);
}

// The Node-API addon (lib__LIB_BASE___napi next to the build), when it loads:
// its functions read JS values directly. Arguments it cannot convert as the
// JSON path would go to the wasm module. ZIG_ANYTHING_NAPI=0 turns it off.
let napi = null;
function loadNapi() {
  if (napi !== null) return napi;
  napi = false;
  // ZIG_ANYTHING_LIB_<UNIT> asks for one exact build: the addon stays off.
  if (env.ZIG_ANYTHING_NAPI === "0" || cfg.lib || !globalThis.process || typeof process.dlopen !== "function") return napi;
  try {
    const plat = process.platform;
    const file = (plat === "win32" ? "" : "lib") + "__LIB_BASE___napi" + (plat === "darwin" ? ".dylib" : plat === "win32" ? ".dll" : ".so");
    const path = env.ZIG_ANYTHING_NAPI___UNITENV__ || decodeURIComponent(new URL("../lib/" + file, LIB_DIR).pathname);
    const m = { exports: {} };
    process.dlopen(m, path);
    napi = m.exports.init(
      (name, args) => wasmCallPort(name, args),
      (type, message) => { throw makeError(type, message); },
      (json) => __zaDec(JSON.parse(json)),
    );
  } catch {
    napi = false;
  }
  return napi;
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

/** Writes the JSON array of `args` into the reused input buffer; returns its length. */
function putArgs(x, f, args) {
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
  return w.written;
}

// Objects of ported classes: freed in the port when collected here.
const objects = new FinalizationRegistry((h) => {
  try { load().za_obj_free(h); } catch {}
});
const methodNames = new Map();

function readTagged(x, f, n) {
  if (n < 0) {
    if (n === -2147483648) throw new RangeError("zig-anything: the port ran out of memory");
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

/** A class with the original's methods whose objects live in the port. In
 *  mode old, with the kill switch, or when the port cannot load (and not
 *  strict), `new` gives an object of the original class instead. */
export function classProxy(name, original) {
  const cid = FIDS.get(name);
  const P = class {
    constructor(...args) {
      if (original && (cfg.mode !== "new" || cfg.off)) return new original(...args);
      let x;
      try {
        x = load();
      } catch (e) {
        if (!original || cfg.strict) throw e;
        log(cfg.fallbackLog, UNIT + "." + name + " load: " + e.message);
        return new original(...args);
      }
      const f = fastState(x);
      const len = putArgs(x, f, fill(name + ".new", args));
      const h = readTagged(x, f, x.za_obj_new(cid, f.inPtr, len, f.outPtr, f.outCap));
      Object.defineProperty(this, "__zaH", { value: h });
      objects.register(this, h);
    }
  };
  for (const m of CLASSES[name] || []) {
    P.prototype[m] = function (...args) {
      const x = load();
      const f = fastState(x);
      let np = methodNames.get(m);
      if (!np) {
        const bytes = enc.encode(m);
        const p = x.za_alloc(bytes.length);
        new Uint8Array(x.memory.buffer, p, bytes.length).set(bytes);
        methodNames.set(m, (np = [p, bytes.length]));
      }
      const len = putArgs(x, f, fill(name + "#" + m, args));
      return readTagged(x, f, x.za_obj_call(this.__zaH, np[0], np[1], f.inPtr, len, f.outPtr, f.outCap));
    };
  }
  Object.defineProperty(P, "name", { value: name });
  return P;
}

export function __zaCallPort(name, args) {
  args = fill(name, args);
  const n = napi === null ? loadNapi() : napi;
  const nf = n && n[name];
  if (nf) return nf(...args);
  return wasmCallPort(name, args);
}

function wasmCallPort(name, args) {
  const x = load();
  const f = fastState(x);
  if (!f.ok) return callByName(x, name, args);
  const len = putArgs(x, f, args);
  let n = x.za_call_id(FIDS.get(name), f.inPtr, len, f.outPtr, f.outCap);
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

// Shadow mode for an async original: compare what its Promise settles to.
async function shadowAsync(name, original, args) {
  if (!cfg.strict) {
    try { load(); } catch (e) {
      log(cfg.fallbackLog, UNIT + "." + name + " load: " + e.message);
      return original(...args);
    }
  }
  let want, got;
  try { want = ["ok", __zaDumps(await original(...args))]; } catch (e) { want = ["err", __zaErrorType(e), e]; }
  try { got = ["ok", __zaDumps(__zaCallPort(name, args))]; } catch (e) { got = ["err", __zaErrorType(e)]; }
  if (want[0] !== got[0] || want[1] !== got[1]) {
    log(cfg.shadowLog, JSON.stringify({ unit: UNIT, fn: name, original: want.slice(0, 2), port: got.slice(0, 2) }));
  }
  if (want[0] === "err") throw want[2];
  return __zaDec(JSON.parse(want[1]));
}

// Batch classes: [class name, function, position of the batched parameter].
const BATCHES = __BATCHES__;
const batchRegistry = typeof FinalizationRegistry === "function" ? new FinalizationRegistry(([x, h]) => x.za_batch_free(h)) : null;

/** Keeps `items` in the Zig port. `run(...args)` calls the function over
 *  every item, with the item at the batched position and `args` around it,
 *  and returns the array of results; the first failing item throws its
 *  error, as a loop would. Without the port (mode old, kill switch, no
 *  module) it loops over the original when one was given. wasm runs on one
 *  thread; the win is crossing the bridge once per run instead of per item. */
class ZaBatch {
  constructor(fn, param, items, original) {
    this.fn = fn;
    this.param = param;
    this.items = Array.from(items);
    this.original = original;
    this.h = 0;
    if (original && (cfg.mode === "old" || cfg.off)) return;
    let x;
    try {
      x = load();
      if (typeof x.za_batch_new !== "function" || !fastState(x).ok) throw new Error("zig-anything: the module has no batch entry points (rebuild it)");
    } catch (e) {
      if (!original || cfg.strict) throw e;
      log(cfg.fallbackLog, UNIT + "." + fn + " batch load: " + e.message);
      return;
    }
    const bytes = enc.encode("[" + this.items.map(__zaDumps).join(",") + "]");
    const p = put(x, bytes);
    this.h = x.za_batch_new(FIDS.get(fn), param, p, bytes.length);
    x.za_free(p, Math.max(1, bytes.length));
    if (!this.h) throw new RangeError("zig-anything: za_batch_new failed");
    this.x = x;
    if (batchRegistry) batchRegistry.register(this, [x, this.h], this);
  }

  get length() {
    return this.items.length;
  }

  run(...args) {
    if (!this.h) {
      const p = this.param, before = args.slice(0, p), after = args.slice(p);
      return this.items.map((it) => this.original(...before, it, ...after));
    }
    const x = this.x, f = fastState(x);
    const len = putArgs(x, f, args);
    let n = x.za_batch_run(this.h, f.inPtr, len, 1, f.outPtr, f.outCap);
    if (n < 0) {
      if (n === -2147483648) throw new RangeError("zig-anything: za_batch_run ran out of memory");
      x.za_free(f.outPtr, f.outCap);
      f.outCap = Math.max(f.outCap * 2, -n);
      f.outPtr = x.za_alloc(f.outCap);
      n = x.za_batch_fetch(this.h, f.outPtr, f.outCap);
    }
    const out = new Uint8Array(x.memory.buffer, f.outPtr, n);
    const v = JSON.parse(dec.decode(out.subarray(1)));
    if (out[0] === 111) return __zaDec(v);
    throw makeError(v.type, v.message);
  }

  close() {
    if (this.h) {
      if (batchRegistry) batchRegistry.unregister(this);
      this.x.za_batch_free(this.h);
      this.h = 0;
    }
  }
}

function batchClass(clsName, fn, param, original) {
  const C = class extends ZaBatch {
    constructor(items) {
      super(fn, param, items, original);
    }
  };
  Object.defineProperty(C, "name", { value: clsName });
  return C;
}

/** Returns {name: wrappedFunction} for the given originals, plus the batch
 *  classes (falling back to the originals when the port cannot load). */
export function install(originals) {
  const out = {};
  for (const name of FUNCTIONS) {
    if (typeof originals[name] !== "function") continue;
    if (name in CLASSES) {
      out[name] = classProxy(name, originals[name]);
      continue;
    }
    const w = wrap(name, originals[name]);
    const o = originals[name];
    out[name] = ASYNC.has(name) ? async (...a) => (cfg.mode === "shadow" && !cfg.off ? shadowAsync(name, o, a) : w(...a)) : w;
  }
  for (const [cls, fn, p] of BATCHES) if (typeof originals[fn] === "function") out[cls] = batchClass(cls, fn, p, originals[fn]);
  return out;
}

__EXPORTS__
