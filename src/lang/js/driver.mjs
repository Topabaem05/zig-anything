// zig-anything JavaScript/TypeScript driver. The codec is prepended when the
// file is written.
//
//   driver.mjs analyze <file>           print analyze@1 JSON
//   driver.mjs original <unit.json>     JSONL requests on stdin -> outcomes
//   driver.mjs port <unit.json>         same, through the generated wrapper
//   driver.mjs bench <unit.json> <cases.jsonl> <ms>
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";

function splitTop(s) {
  const out = [];
  let depth = 0, cur = "", quote = null;
  for (const ch of s) {
    if (quote) {
      cur += ch;
      if (ch === quote) quote = null;
      continue;
    }
    if (ch === '"' || ch === "'" || ch === "`") { quote = ch; cur += ch; continue; }
    if ("([{<".includes(ch)) depth++;
    if (")]}>".includes(ch)) depth--;
    if (ch === "," && depth === 0) { out.push(cur); cur = ""; continue; }
    cur += ch;
  }
  if (cur.trim()) out.push(cur);
  return out.map((x) => x.trim()).filter(Boolean);
}

function jsdoc(src, pos) {
  const before = src.slice(0, pos);
  const m = before.match(/\/\*\*((?:(?!\*\/)[\s\S])*)\*\/\s*$/);
  const types = {};
  let returns = null;
  if (m) {
    for (const p of m[1].matchAll(/@param\s+\{([^}]+)\}\s+\[?([A-Za-z_$][\w$]*)/g)) types[p[2]] = p[1].trim();
    const r = m[1].match(/@returns?\s+\{([^}]+)\}/);
    if (r) returns = r[1].trim();
  }
  return { types, returns };
}

// Index just after the brace that closes the one at `open` (strings,
// template literals and comments skipped).
function closeBrace(src, open) {
  let depth = 0, quote = null;
  for (let i = open; i < src.length; i++) {
    const c = src[i];
    if (quote) {
      if (c === "\\") i++;
      else if (c === quote) quote = null;
      continue;
    }
    if (c === '"' || c === "'" || c === "`") quote = c;
    else if (c === "/" && src[i + 1] === "/") i = src.indexOf("\n", i) < 0 ? src.length : src.indexOf("\n", i);
    else if (c === "/" && src[i + 1] === "*") i = src.indexOf("*/", i + 2) + 1;
    else if (c === "{") depth++;
    else if (c === "}" && --depth === 0) return i + 1;
  }
  return src.length;
}

function paramList(plist, doc, name, line, risks) {
  const params = [];
  for (const raw of splitTop(plist)) {
    if (raw.startsWith("...") || raw.startsWith("{") || raw.startsWith("[")) {
      risks.push({ line, kind: "signature", detail: name + ": rest or destructured parameter '" + raw + "'; skipped" });
      return null;
    }
    // TS parameter properties (`private x: number`) are plain parameters here.
    const noDefault = raw.split("=")[0].replace(/^(public|private|protected|readonly)\s+/, "").trim();
    const [pn, ...rest] = noDefault.split(":");
    const pname = pn.replace("?", "").trim();
    const p = { name: pname, type: rest.length ? rest.join(":").trim() : (doc.types[pname] || "num") };
    const eq = raw.indexOf("=");
    if (eq >= 0 || pn.includes("?")) p.optional = true;
    if (eq >= 0) {
      // A literal default as JSON: wrappers fill omitted arguments with it.
      let d = raw.slice(eq + 1).trim();
      const sq = /^'([^'\\"]*)'$/.exec(d);
      if (sq) d = JSON.stringify(sq[1]);
      try { JSON.parse(d); p.default = d; } catch {}
    }
    params.push(p);
  }
  return params;
}

// `export class Name { constructor(...) {...} method(...): T {...} }`: a unit
// entry of kind "class" with the constructor's parameters and the public
// instance methods. Static, getter/setter, #private and async methods stay
// in JS as risks.
function analyzeClasses(src, lineOf, functions, risks) {
  for (const m of src.matchAll(/export\s+class\s+([A-Za-z_$][\w$]*)(\s+extends\s+[\w$.]+)?\s*(<[^>{]*>)?\s*\{/g)) {
    const name = m[1];
    const line = lineOf(m.index);
    if (m[3]) {
      risks.push({ line, kind: "class", detail: "class " + name + " has type parameters; kept in JS" });
      continue;
    }
    if (m[2]) risks.push({ line, kind: "class", detail: "class " + name + m[2] + ": only its own methods are ported" });
    const open = m.index + m[0].length - 1;
    const end = closeBrace(src, open);
    let params = [];
    const methods = [];
    // Members at depth 1 of the class body.
    let i = open + 1;
    let ok = true;
    while (i < end - 1) {
      const rest = src.slice(i, end - 1);
      const mm = rest.match(/^\s*((?:static|async|get|set|public|private|protected|readonly)\s+)*(#?[A-Za-z_$][\w$]*)\s*(\?)?\s*(<[^>(]*>)?\s*\(([^)]*)\)\s*(?::\s*([^{;]+?))?\s*\{/);
      if (!mm) {
        // A field or something else: skip to the end of the statement.
        const semi = rest.search(/[;\n]/);
        if (semi < 0) break;
        const brace = rest.indexOf("{");
        if (brace >= 0 && brace < semi) i = closeBrace(src, i + brace);
        else i += semi + 1;
        continue;
      }
      const mods = mm[1] || "";
      const mname = mm[2];
      const mline = lineOf(i + mm[0].length);
      const bodyOpen = i + mm[0].length - 1;
      i = closeBrace(src, bodyOpen);
      if (mname === "constructor") {
        const ps = paramList(mm[5], jsdoc(src, bodyOpen), name + ".constructor", mline, risks);
        if (!ps) { ok = false; break; }
        params = ps;
        continue;
      }
      if (/\b(static|get|set|async|private|protected)\b/.test(mods) || mname.startsWith("#") || mm[4]) {
        risks.push({ line: mline, kind: "class", detail: name + "." + mname.replace("#", "") + " is static, an accessor, async, private or generic; kept in JS" });
        continue;
      }
      const doc = jsdoc(src, i);
      const ps = paramList(mm[5], doc, name + "." + mname, mline, risks);
      if (!ps) continue;
      methods.push({ name: mname, params: ps, returns: (mm[6] || doc.returns || "any").trim(), line: mline });
    }
    if (!ok) continue;
    functions.push({ name, kind: "class", params, methods, returns: name, line });
  }
}

function analyze(path) {
  const src = readFileSync(path, "utf8");
  const functions = [], risks = [];
  const lineOf = (i) => src.slice(0, i).split("\n").length;
  const re = /export\s+(async\s+)?function\s*(\*)?\s*([A-Za-z_$][\w$]*)\s*(<[^>]*>)?\s*\(([^)]*)\)\s*(?::\s*([^{]+?))?\s*\{|export\s+(const|let|var)\s+([A-Za-z_$][\w$]*)\s*(?::[^=]+)?=\s*(async\s+)?(?:function\s*\(([^)]*)\)|\(([^)]*)\)\s*(?::\s*([^=]+?))?\s*=>)/g;
  for (const m of src.matchAll(re)) {
    const line = lineOf(m.index);
    const isDecl = m[3] !== undefined;
    const name = isDecl ? m[3] : m[8];
    const isAsync = isDecl ? !!m[1] : !!m[9];
    if (m[2]) {
      risks.push({ line, kind: "generator", detail: name + " is a generator; skipped" });
      continue;
    }
    const plist = isDecl ? m[5] : (m[10] ?? m[11] ?? "");
    const doc = jsdoc(src, m.index);
    const params = [];
    let ok = true;
    for (const raw of splitTop(plist)) {
      if (raw.startsWith("...") || raw.startsWith("{") || raw.startsWith("[")) {
        risks.push({ line, kind: "signature", detail: name + ": rest or destructured parameter '" + raw + "'; skipped" });
        ok = false;
        break;
      }
      const noDefault = raw.split("=")[0].trim();
      const [pn, ...rest] = noDefault.split(":");
      const pname = pn.replace("?", "").trim();
      const ptype = rest.length ? rest.join(":").trim() : (doc.types[pname] || "num");
      const p = { name: pname, type: ptype };
      const eq = raw.indexOf("=");
      if (eq >= 0 || pn.includes("?")) p.optional = true;
      if (eq >= 0) {
        let d = raw.slice(eq + 1).trim();
        const sq = /^'([^'\\"]*)'$/.exec(d);
        if (sq) d = JSON.stringify(sq[1]);
        try { JSON.parse(d); p.default = d; } catch {}
      }
      params.push(p);
    }
    if (!ok) continue;
    let returns = (isDecl ? m[6] : m[12])?.trim() || doc.returns || "any";
    // async: the port returns what the Promise settles to.
    const pm = isAsync && /^Promise\s*<([\s\S]*)>$/.exec(returns);
    if (pm) returns = pm[1].trim();
    // An async function's port computes the value; the wrapper returns it as
    // a Promise (and a thrown error as a rejection), as the original does.
    const generics = isDecl && m[4] ? splitTop(m[4].slice(1, -1)).map((g) => g.split(/\s|=|extends/)[0].trim()).filter(Boolean) : [];
    functions.push({ name, params, returns, line, kind: isDecl ? "function" : m[7], awaits: isAsync, generics });
    if (!isDecl && m[7] === "const") {
      risks.push({ line, kind: "binding", detail: name + " is `export const`; `enable` cannot rebind it (use `export function`)" });
    }
  }
  analyzeClasses(src, lineOf, functions, risks);
  for (const m of src.matchAll(/\b(Math\.random|Date\.now|new Date\(\)|performance\.now|crypto\.)/g)) {
    risks.push({ line: lineOf(m.index), kind: "nondeterministic", detail: "uses " + m[1] });
  }
  for (const m of src.matchAll(/\b(fetch|require\(["']fs|readFileSync|writeFileSync|console\.log)\b/g)) {
    risks.push({ line: lineOf(m.index), kind: "io", detail: "uses " + m[1] });
  }
  process.stdout.write(JSON.stringify({ schema: "zig-anything/analyze@1", lang: "js", source: path, functions, risks }) + "\n");
}

// --pin-clock: Date and Math.random are fixed for the original; zart gives
// the port the same values (zart.timeMs, zart.random: CPython's MT19937
// after random.seed(0), restarted at every call).
const PIN_MS = 1700000000000;
let pinned = false;

function mtSeed0() {
  const mt = new Uint32Array(624);
  const init = (s) => {
    mt[0] = s;
    for (let i = 1; i < 624; i++) mt[i] = (Math.imul(1812433253, mt[i - 1] ^ (mt[i - 1] >>> 30)) + i) >>> 0;
  };
  init(19650218);
  let i = 1, j = 0;
  for (let k = 624; k > 0; k--) {
    mt[i] = ((mt[i] ^ Math.imul(mt[i - 1] ^ (mt[i - 1] >>> 30), 1664525)) + 0 + j) >>> 0;
    i++; j++;
    if (i >= 624) { mt[0] = mt[623]; i = 1; }
    if (j >= 1) j = 0;
  }
  for (let k = 623; k > 0; k--) {
    mt[i] = ((mt[i] ^ Math.imul(mt[i - 1] ^ (mt[i - 1] >>> 30), 1566083941)) - i) >>> 0;
    i++;
    if (i >= 624) { mt[0] = mt[623]; i = 1; }
  }
  mt[0] = 0x80000000;
  let index = 624;
  const next = () => {
    if (index >= 624) {
      for (let kk = 0; kk < 624; kk++) {
        const y = (mt[kk] & 0x80000000) | (mt[(kk + 1) % 624] & 0x7fffffff);
        mt[kk] = mt[(kk + 397) % 624] ^ (y >>> 1) ^ (y & 1 ? 0x9908b0df : 0);
      }
      index = 0;
    }
    let y = mt[index++];
    y ^= y >>> 11;
    y ^= (y << 7) & 0x9d2c5680;
    y ^= (y << 15) & 0xefc60000;
    y ^= y >>> 18;
    return y >>> 0;
  };
  return () => ((next() >>> 5) * 67108864 + (next() >>> 6)) / 9007199254740992;
}

function pinOriginal() {
  const RealDate = Date;
  class PinnedDate extends RealDate {
    constructor(...a) { if (a.length === 0) super(PIN_MS); else super(...a); }
    static now() { return PIN_MS; }
  }
  globalThis.Date = PinnedDate;
  pinned = true;
}

async function call(fn, args) {
  if (pinned) Math.random = mtSeed0();
  try {
    let v = fn(...args);
    // Async functions: the outcome is what the Promise settles to.
    if (v && typeof v.then === "function") v = await v;
    return '{"ok":' + __zaDumps(v) + "}";
  } catch (e) {
    return '{"err":{"type":' + JSON.stringify(__zaErrorType(e)) + ',"message":' + JSON.stringify(String(e && e.message !== undefined ? e.message : e)) + "}}";
  }
}

async function readStdin() {
  const chunks = [];
  for await (const c of process.stdin) chunks.push(c);
  return Buffer.concat(chunks).toString("utf8");
}

// A class case: construct, then call each method in turn; the outcome is the
// outcome of each call, up to the first error.
async function script(cls, init, calls) {
  if (pinned) Math.random = mtSeed0();
  let obj;
  try {
    obj = new cls(...init.map(__zaDec));
  } catch (e) {
    return '{"err":{"type":' + JSON.stringify(__zaErrorType(e)) + ',"message":' + JSON.stringify(String(e && e.message !== undefined ? e.message : e)) + "}}";
  }
  const steps = [];
  for (const [m, args] of calls) {
    try {
      let v = obj[m](...args.map(__zaDec));
      if (v && typeof v.then === "function") v = await v;
      steps.push('{"ok":' + __zaDumps(v) + "}");
    } catch (e) {
      steps.push('{"err":{"type":' + JSON.stringify(__zaErrorType(e)) + "}}");
      break;
    }
  }
  return '{"ok":[' + steps.join(",") + "]}";
}

async function serve(mod, unit) {
  const classes = new Set((unit.functions || []).filter((f) => f.kind === "class").map((f) => f.name));
  const lines = (await readStdin()).split("\n").filter((l) => l.trim());
  const out = [];
  for (const line of lines) {
    const req = JSON.parse(line);
    if (classes.has(req.fn)) {
      out.push(typeof mod[req.fn] === "function" ? await script(mod[req.fn], req.args[0], req.args[1]) : '{"err":{"type":"ZartUnknownFunction","message":' + JSON.stringify(req.fn) + "}}");
      continue;
    }
    const fn = mod[req.fn];
    if (typeof fn !== "function") {
      out.push('{"err":{"type":"ZartUnknownFunction","message":' + JSON.stringify(req.fn) + "}}");
      continue;
    }
    out.push(await call(fn, req.args.map(__zaDec)));
  }
  process.stdout.write(out.join("\n") + (out.length ? "\n" : ""));
}

// --resolve-from: bare package names the original cannot resolve from its
// own folder resolve from this folder's node_modules.
async function resolveFrom(dir) {
  const { register } = await import("node:module");
  const parent = pathToFileURL(resolve(dir) + "/").href + "package.json";
  const hook = "export async function resolve(spec, ctx, next) { try { return await next(spec, ctx); } catch (e) {" +
    " if (/^(\\.|\\/|file:|node:|data:)/.test(spec)) throw e; return next(spec, { ...ctx, parentURL: " + JSON.stringify(parent) + " }); } }";
  register("data:text/javascript," + encodeURIComponent(hook));
}

async function loadOriginal(unit) {
  process.env.ZIG_ANYTHING_IMPORTING = "1";
  try {
    if (unit.resolve_from) await resolveFrom(unit.resolve_from);
    // --module: the built JS output instead of the source.
    return await import(pathToFileURL(resolve(unit.js_module || unit.source)).href);
  } finally {
    delete process.env.ZIG_ANYTHING_IMPORTING;
  }
}

async function loadPort(unit) {
  process.env.ZIG_ANYTHING_MODE = "new";
  process.env.ZIG_ANYTHING_STRICT = "1";
  return await import(pathToFileURL(resolve(unit.wrapper)).href);
}

async function bench(unit, casesPath, minMs) {
  const orig = await loadOriginal(unit);
  const port = await loadPort(unit);
  const byFn = new Map();
  for (const line of readFileSync(casesPath, "utf8").split("\n")) {
    if (!line.trim()) continue;
    const c = JSON.parse(line);
    if (c.flaky) continue;
    if (!byFn.has(c.fn)) byFn.set(c.fn, []);
    byFn.get(c.fn).push(c.args.map(__zaDec));
  }
  const rows = [];
  for (const [name, list] of [...byFn].sort()) {
    const row = { fn: name, calls: list.length };
    for (const [side, mod] of [["original", orig], ["port", port]]) {
      const fn = mod[name];
      let rounds = 0;
      const start = process.hrtime.bigint();
      let elapsed = 0;
      for (;;) {
        for (const a of list) { try { fn(...a); } catch {} }
        rounds++;
        elapsed = Number(process.hrtime.bigint() - start);
        if (elapsed / 1e6 >= minMs) break;
      }
      row[side + "_ns"] = Math.floor(elapsed / (rounds * Math.max(1, list.length)));
      if (side === "port" && typeof port.__zaStats === "function") {
        port.__zaStats(true);
        const base = port.__zaStats();
        if (base) {
          for (const a of list) { try { fn(...a); } catch {} }
          const s = port.__zaStats();
          row.port_native_allocs = Math.round((s.allocs / Math.max(1, list.length)) * 1000) / 1000;
          row.port_native_peak = Math.max(0, s.peak - base.live);
        }
      }
    }
    rows.push(row);
  }
  process.stdout.write(JSON.stringify({ schema: "zig-anything/bench@1", functions: rows }) + "\n");
}

const [mode, arg, arg2, arg3] = process.argv.slice(2);
if (mode === "analyze") {
  analyze(arg);
} else {
  const unit = JSON.parse(readFileSync(arg, "utf8"));
  // Output from console.log inside the unit must not reach the protocol stream.
  console.log = () => {};
  if (mode === "original") {
    if (unit.pin_clock) pinOriginal();
    await serve(await loadOriginal(unit), unit);
  } else if (mode === "port") {
    const port = await loadPort(unit);
    if (unit.pin_clock) port.__zaPin(true);
    await serve(port, unit);
  }
  else if (mode === "bench") await bench(unit, arg2, Number(arg3));
  else { process.stderr.write("unknown mode " + mode + "\n"); process.exit(2); }
}
