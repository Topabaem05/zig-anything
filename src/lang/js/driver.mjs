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
    if (isAsync || m[2]) {
      risks.push({ line, kind: isAsync ? "async" : "generator", detail: name + " is " + (isAsync ? "async" : "a generator") + "; skipped" });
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
      params.push({ name: pname, type: ptype });
    }
    if (!ok) continue;
    const returns = (isDecl ? m[6] : m[12])?.trim() || doc.returns || "any";
    functions.push({ name, params, returns, line, kind: isDecl ? "function" : m[7] });
    if (!isDecl && m[7] === "const") {
      risks.push({ line, kind: "binding", detail: name + " is `export const`; `enable` cannot rebind it (use `export function`)" });
    }
  }
  for (const m of src.matchAll(/\b(Math\.random|Date\.now|new Date\(\)|performance\.now|crypto\.)/g)) {
    risks.push({ line: lineOf(m.index), kind: "nondeterministic", detail: "uses " + m[1] });
  }
  for (const m of src.matchAll(/\b(fetch|require\(["']fs|readFileSync|writeFileSync|console\.log)\b/g)) {
    risks.push({ line: lineOf(m.index), kind: "io", detail: "uses " + m[1] });
  }
  process.stdout.write(JSON.stringify({ schema: "zig-anything/analyze@1", lang: "js", source: path, functions, risks }) + "\n");
}

async function call(fn, args) {
  try {
    return '{"ok":' + __zaDumps(fn(...args)) + "}";
  } catch (e) {
    return '{"err":{"type":' + JSON.stringify(__zaErrorType(e)) + ',"message":' + JSON.stringify(String(e && e.message !== undefined ? e.message : e)) + "}}";
  }
}

async function readStdin() {
  const chunks = [];
  for await (const c of process.stdin) chunks.push(c);
  return Buffer.concat(chunks).toString("utf8");
}

async function serve(mod) {
  const lines = (await readStdin()).split("\n").filter((l) => l.trim());
  const out = [];
  for (const line of lines) {
    const req = JSON.parse(line);
    const fn = mod[req.fn];
    if (typeof fn !== "function") {
      out.push('{"err":{"type":"ZartUnknownFunction","message":' + JSON.stringify(req.fn) + "}}");
      continue;
    }
    out.push(await call(fn, req.args.map(__zaDec)));
  }
  process.stdout.write(out.join("\n") + (out.length ? "\n" : ""));
}

async function loadOriginal(unit) {
  process.env.ZIG_ANYTHING_IMPORTING = "1";
  try {
    return await import(pathToFileURL(resolve(unit.source)).href);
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
  if (mode === "original") await serve(await loadOriginal(unit));
  else if (mode === "port") await serve(await loadPort(unit));
  else if (mode === "bench") await bench(unit, arg2, Number(arg3));
  else { process.stderr.write("unknown mode " + mode + "\n"); process.exit(2); }
}
