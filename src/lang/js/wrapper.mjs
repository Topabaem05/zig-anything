
// ---- zig-anything wrapper for unit "__UNIT__". Generated; do not edit.
//
// Runs the Zig port compiled to WebAssembly. Environment (Node):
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

let inst = null;
function load() {
  if (inst) return inst;
  const path = env.ZIG_ANYTHING_LIB___UNITENV__ || new URL("__LIB_BASE__.wasm", LIB_DIR);
  const mod = new WebAssembly.Module(readFileSync(path));
  const i = new WebAssembly.Instance(mod, {});
  if (i.exports.za_abi_version() !== 1) throw new Error("zig-anything: unsupported ABI version");
  inst = i.exports;
  return inst;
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

export function __zaCallPort(name, args) {
  const x = load();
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

function log(varName, text) {
  if (env[varName]) appendFileSync(env[varName], text + "\n");
}

function wrap(name, original) {
  return function (...args) {
    const mode = env.ZIG_ANYTHING_MODE || "new";
    if (original && (mode === "old" || env.ZIG_ANYTHING_UNIT___UNITENV__ === "original")) return original(...args);
    if (original && env.ZIG_ANYTHING_STRICT !== "1") {
      try { load(); } catch (e) {
        log("ZIG_ANYTHING_FALLBACK_LOG", UNIT + "." + name + " load: " + e.message);
        return original(...args);
      }
    }
    if (original && mode === "shadow") {
      let want, got;
      try { want = ["ok", __zaDumps(original(...args))]; } catch (e) { want = ["err", __zaErrorType(e), e]; }
      try { got = ["ok", __zaDumps(__zaCallPort(name, args))]; } catch (e) { got = ["err", __zaErrorType(e)]; }
      if (want[0] !== got[0] || want[1] !== got[1]) {
        log("ZIG_ANYTHING_SHADOW_LOG", JSON.stringify({ unit: UNIT, fn: name, original: want.slice(0, 2), port: got.slice(0, 2) }));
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
