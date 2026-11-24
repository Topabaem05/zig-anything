// zig-anything profile summary for Node. Generated; do not edit.
//   node profile_node.mjs <cpu-prof dir> <out.json> <wall seconds> <exit code>
// Reads the .cpuprofile that `node --cpu-prof` wrote and writes the
// functions of files under the current folder: self and inclusive seconds
// (sampled, so no call counts) and callers.
import { readdirSync, readFileSync, writeFileSync, realpathSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const [dir, outPath, wallS, exitS] = process.argv.slice(2);
const root = realpathSync(process.cwd()) + "/";
const file = readdirSync(dir).find((f) => f.endsWith(".cpuprofile"));
const prof = JSON.parse(readFileSync(join(dir, file), "utf8"));
const byId = new Map(prof.nodes.map((n) => [n.id, n]));
const parent = new Map();
for (const n of prof.nodes) for (const c of n.children || []) parent.set(c, n.id);
const pathOf = (url) => {
  if (!url) return "";
  try { return url.startsWith("file:") ? fileURLToPath(url) : url; } catch { return url; }
};
const ours = (p) => p.startsWith(root) && !p.includes("/node_modules/");
const keyOf = (n) => {
  const cf = n.callFrame;
  return pathOf(cf.url) + ":" + (cf.lineNumber + 1) + ":" + (cf.functionName || "(anonymous)");
};
const fns = new Map();
const get = (n) => {
  const k = keyOf(n);
  if (!fns.has(k)) {
    const cf = n.callFrame;
    fns.set(k, { name: cf.functionName || "(anonymous)", file: pathOf(cf.url), line: cf.lineNumber + 1, calls: null, self: 0, incl: 0, callers: new Map() });
  }
  return fns.get(k);
};
const natives = new Map();
for (let i = 0; i < prof.samples.length; i++) {
  const dt = (prof.timeDeltas[i] || 0) / 1e6;
  let id = prof.samples[i];
  const leaf = byId.get(id);
  const seen = new Set();
  let first = true;
  while (id !== undefined) {
    const n = byId.get(id);
    const f = get(n);
    if (first) {
      f.self += dt;
      if (!n.callFrame.url && n.callFrame.functionName && !n.callFrame.functionName.startsWith("(")) {
        natives.set(n.callFrame.functionName, (natives.get(n.callFrame.functionName) || 0) + dt);
      }
      first = false;
    }
    const k = keyOf(n);
    if (!seen.has(k)) {
      seen.add(k);
      f.incl += dt;
      const p = parent.get(id);
      if (p !== undefined) {
        const pk = keyOf(byId.get(p));
        f.callers.set(pk, (f.callers.get(pk) || 0) + dt);
      }
    }
    id = parent.get(id);
  }
  void leaf;
}
const functions = [];
for (const f of fns.values()) {
  if (!ours(f.file)) continue;
  const callers = [...f.callers].sort((a, b) => b[1] - a[1]).slice(0, 5).map(([k, t]) => {
    const c = fns.get(k);
    return { name: c.name, file: c.file, line: c.line, calls: null, time: t };
  });
  functions.push({ ...f, callers });
}
const native = [...natives].sort((a, b) => b[1] - a[1]).slice(0, 10).map(([name, self]) => ({ name, self }));
writeFileSync(outPath, JSON.stringify({ lang: "js", wall: Number(wallS), cpu: null, exit: Number(exitS), functions, native }));
