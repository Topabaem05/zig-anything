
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
const NAPI_DIR = new URL(__NAPI_DIR_REL__ + "/", import.meta.url);
// A package keeps an addon per platform (napi/<platform>-<arch>/); where
// none matches, the wasm module runs.
const NAPI_PER_PLATFORM = __NAPI_PER_PLATFORM__;
function loadNapi() {
  if (napi !== null) return napi;
  napi = false;
  // ZIG_ANYTHING_LIB_<UNIT> asks for one exact build: the addon stays off.
  if (env.ZIG_ANYTHING_NAPI === "0" || cfg.lib || !globalThis.process || typeof process.dlopen !== "function") return napi;
  try {
    const plat = process.platform;
    const file = (plat === "win32" ? "" : "lib") + "__LIB_BASE___napi" + (plat === "darwin" ? ".dylib" : plat === "win32" ? ".dll" : ".so");
    const rel = NAPI_PER_PLATFORM ? plat + "-" + process.arch + "/" + file : file;
    const path = env.ZIG_ANYTHING_NAPI___UNITENV__ || decodeURIComponent(new URL(rel, NAPI_DIR).pathname);
    const m = { exports: {} };
    process.dlopen(m, path);
    napi = m.exports.init(
      (name, args) => wasmCallPort(name, unpackArgs(napi.__pack[name], args)),
      (type, message) => { throw makeError(type, message); },
      (json) => __zaDec(JSON.parse(json)),
      (args) => {
        let json = "[";
        for (let i = 0; i < args.length; i++) json += (i ? "," : "") + __zaDumps(args[i]);
        return json + "]";
      },
      (json) => {
        const v = JSON.parse(json);
        if ("ok" in v) return __zaDec(v.ok);
        throw makeError(v.err.type, v.err.message);
      },
    );
    if (!napi.__pack) napi.__pack = {}; // an addon from an older zart
  } catch {
    napi = false;
  }
  return napi;
}

// Number arrays cross to the addon as one Float64Array each (the addon's
// __pack lists the parameters: 2 for number[], 1 for number), read in one
// step instead of element by element. A parameter that is not a plain
// array of numbers keeps the JSON path.
function packNumbers(a) {
  if (!Array.isArray(a)) return null;
  const out = new Float64Array(a.length);
  for (let i = 0; i < a.length; i++) {
    const x = a[i];
    if (typeof x !== "number") return null; // holes too
    out[i] = x;
  }
  return out;
}

// Batch items of number[]: all numbers in one array, and the offsets.
function packLists(items) {
  let total = 0;
  for (const a of items) {
    if (!Array.isArray(a)) return null;
    total += a.length;
  }
  const data = new Float64Array(total), offs = new Float64Array(items.length + 1);
  let k = 0;
  for (let i = 0; i < items.length; i++) {
    const a = items[i];
    offs[i] = k;
    for (let j = 0; j < a.length; j++) {
      const x = a[j];
      if (typeof x !== "number") return null;
      data[k++] = x;
    }
  }
  offs[items.length] = k;
  return [data, offs];
}

// `args` with the number[] parameters packed (kinds: __pack of the
// function, `skip` the batched position), or null for the JSON path.
function packArgs(kinds, args, skip = -1) {
  if (args.length !== kinds.length - (skip >= 0 ? 1 : 0)) return args;
  let out = args;
  for (let j = 0; j < kinds.length; j++) {
    if (kinds[j] !== 2 || j === skip) continue;
    const i = skip >= 0 && j > skip ? j - 1 : j;
    const p = packNumbers(args[i]);
    if (p === null) return null;
    if (out === args) out = args.slice();
    out[i] = p;
  }
  return out;
}

// The arguments as the caller gave them, for the JSON path.
function unpackArgs(kinds, args) {
  if (!kinds) return args;
  return args.map((a, i) => (kinds[i] === 2 && a instanceof Float64Array ? Array.from(a) : a));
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
  // With the Node-API addon, objects live there and the prototype gets its
  // native methods (set on the first construction).
  let nativeNew = null;
  function nativeClass() {
    const n = napi === null ? loadNapi() : napi;
    const c = n && n.__classes && n.__classes[name];
    if (!c) return (nativeNew = false);
    for (const m of CLASSES[name] || []) {
      const nm = c.methods[m];
      if (!nm) continue;
      const key = name + "#" + m;
      const defs = DEFAULTS[key];
      if (!defs) P.prototype[m] = nm;
      else if (defs.every((d) => d === null || d === "\u0000")) {
        // Nothing to fill in: only extra arguments are dropped, as JS does.
        const want = defs.length;
        P.prototype[m] = function () {
          return arguments.length > want ? nm.apply(this, Array.prototype.slice.call(arguments, 0, want)) : nm.apply(this, arguments);
        };
      } else P.prototype[m] = function (...args) { return nm.apply(this, fill(key, args)); };
    }
    return (nativeNew = c.new);
  }
  const P = class {
    constructor(...args) {
      if (original && (cfg.mode !== "new" || cfg.off)) return new original(...args);
      const nn = nativeNew === null ? nativeClass() : nativeNew;
      if (nn) {
        nn(this, ...fill(name + ".new", args));
        return;
      }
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
  if (nf) {
    const kinds = n.__pack[name];
    if (!kinds) return nf(...args);
    const a = packArgs(kinds, args);
    if (a !== null) return nf(...a);
  }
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
 *  error, as a loop would. `runArray(...args)` returns number results as a
 *  Float64Array (BigInt64Array or BigUint64Array for integers past 2^53)
 *  and throws a TypeError for other results.
 *
 *  With the Node-API addon, items the addon converts exactly (numbers,
 *  bools, strings and arrays of them, for functions with number or bool
 *  results) stay as native values and a run uses several threads:
 *  `new XBatch(items, { threads })` sets how many (0, the default, picks
 *  from the measured cost per item; 1 stays on the calling thread). Other
 *  batches cross as JSON to the wasm module and run on one thread; the win
 *  there is crossing the bridge once per run instead of per item. Without
 *  the port (mode old, kill switch, no module) it loops over the original
 *  when one was given. */
class ZaBatch {
  constructor(fn, param, items, original, opts) {
    this.fn = fn;
    this.param = param;
    this.items = Array.from(items);
    this.original = original;
    this.threads = threadsOption(opts);
    this.h = 0;
    this.nh = null;
    if (original && (cfg.mode === "old" || cfg.off)) return;
    const n = napi === null ? loadNapi() : napi;
    if (n && typeof n.__batchNew === "function") {
      this.kinds = n.__pack[fn];
      const kind = this.kinds ? this.kinds[param] : 0;
      const p = kind === 1 ? [packNumbers(this.items), null] : kind === 2 ? packLists(this.items) : null;
      const h = p && p[0] ? n.__batchNew(FIDS.get(fn), param, this.items, p[0], p[1]) : n.__batchNew(FIDS.get(fn), param, this.items);
      if (h !== undefined) {
        this.n = n;
        this.nh = h;
        return;
      }
    }
    this.wasmNew();
  }

  // The wasm batch: for items or arguments the addon leaves to JSON.
  wasmNew() {
    let x;
    try {
      x = load();
      if (typeof x.za_batch_new !== "function" || !fastState(x).ok) throw new Error("zig-anything: the module has no batch entry points (rebuild it)");
    } catch (e) {
      if (!this.original || cfg.strict) throw e;
      log(cfg.fallbackLog, UNIT + "." + this.fn + " batch load: " + e.message);
      return;
    }
    const bytes = enc.encode("[" + this.items.map(__zaDumps).join(",") + "]");
    const p = put(x, bytes);
    this.h = x.za_batch_new(FIDS.get(this.fn), this.param, p, bytes.length);
    x.za_free(p, Math.max(1, bytes.length));
    if (!this.h) throw new RangeError("zig-anything: za_batch_new failed");
    this.x = x;
    if (batchRegistry) batchRegistry.register(this, [x, this.h], this);
  }

  get length() {
    return this.items.length;
  }

  // The addon's typed array of results, or undefined (arguments it leaves
  // to JSON: the wasm batch runs them).
  native(args) {
    const a = this.kinds ? packArgs(this.kinds, args, this.param) : args;
    const r = a === null ? undefined : this.n.__batchRun(this.nh, this.threads, ...a);
    if (r === undefined && !this.h) this.wasmNew();
    return r;
  }

  run(...args) {
    if (this.nh) {
      const r = this.native(args);
      if (r !== undefined) return plainResults(r);
    }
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

  runArray(...args) {
    if (this.nh) {
      const r = this.native(args);
      if (r !== undefined) {
        if (r instanceof Uint8Array) throw new TypeError("zig-anything: runArray needs number results");
        return r;
      }
    }
    return numberArray(this.run(...args));
  }

  close() {
    if (this.nh) {
      this.n.__batchFree(this.nh);
      this.nh = null;
    }
    if (this.h) {
      if (batchRegistry) batchRegistry.unregister(this);
      this.x.za_batch_free(this.h);
      this.h = 0;
    }
  }
}

function threadsOption(opts) {
  const t = typeof opts === "number" ? opts : opts && opts.threads !== undefined ? opts.threads : 0;
  if (!Number.isInteger(t) || t < 0 || t > 0xffffffff) throw new RangeError("zig-anything: threads must be an integer >= 0");
  return t;
}

const MAX_SAFE = BigInt(Number.MAX_SAFE_INTEGER);

// The addon's typed array as run() returns it: what the JSON path gives.
function plainResults(r) {
  if (r instanceof Float64Array) {
    const out = new Array(r.length);
    for (let i = 0; i < r.length; i++) out[i] = r[i];
    return out;
  }
  // Loops: 8x faster than Array.from here.
  const out = new Array(r.length);
  if (r instanceof Uint8Array) {
    for (let i = 0; i < r.length; i++) out[i] = r[i] !== 0;
  } else {
    for (let i = 0; i < r.length; i++) {
      const v = r[i];
      out[i] = v <= MAX_SAFE && v >= -MAX_SAFE ? Number(v) : v;
    }
  }
  return out;
}

// runArray of results that crossed as JSON (or of the original's loop).
function numberArray(v) {
  if (v.every((x) => typeof x === "number")) return Float64Array.from(v);
  if (v.every((x) => typeof x === "bigint" || Number.isInteger(x))) {
    const big = v.map((x) => BigInt(x));
    if (big.every((x) => x >= -(2n ** 63n) && x < 2n ** 63n)) return BigInt64Array.from(big);
    if (big.every((x) => x >= 0n && x < 2n ** 64n)) return BigUint64Array.from(big);
  }
  throw new TypeError("zig-anything: runArray needs number results");
}

function batchClass(clsName, fn, param, original) {
  const C = class extends ZaBatch {
    constructor(items, opts) {
      super(fn, param, items, original, opts);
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
