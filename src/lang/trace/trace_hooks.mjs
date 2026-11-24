// ---- zig-anything module hooks for the Node test tracer. Generated; do not edit.
import { realpathSync } from "node:fs";
import { fileURLToPath } from "node:url";

const TARGET = (() => { try { return realpathSync(process.env.ZIG_ANYTHING_TRACE_SOURCE || ""); } catch { return ""; } })();
const FUNCS = (process.env.ZIG_ANYTHING_TRACE_FUNCS || "").split(",").filter(Boolean);

export async function load(url, context, next) {
  const res = await next(url, context);
  if (!url.startsWith("file:") || res.source == null) return res;
  let path;
  try { path = realpathSync(fileURLToPath(url)); } catch { return res; }
  if (path !== TARGET) return res;
  const src = typeof res.source === "string" ? res.source : new TextDecoder().decode(res.source);
  // `export function f` is a mutable binding inside the module.
  const names = FUNCS.filter((n) => new RegExp("function\\s+" + n + "\\s*\\(").test(src));
  const block = "\n;// zig-anything trace\n" + names.map((n) => `${n} = globalThis.__zaTrace(${JSON.stringify(n)}, ${n});`).join("\n") + "\n";
  return { ...res, source: src + block };
}
