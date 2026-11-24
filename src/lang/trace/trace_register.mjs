// ---- zig-anything test tracer for Node. Generated; do not edit.
// Loaded with NODE_OPTIONS=--import <this file> while zig-anything runs
// your test command. A module hook appends a block to the unit's source
// that wraps its exported `function`s; each call appends
// {"fn":..,"args":[..]} to $ZIG_ANYTHING_TRACE_OUT.
import { register } from "node:module";
import { appendFileSync } from "node:fs";

const OUT = process.env.ZIG_ANYTHING_TRACE_OUT || "";
const seen = new Set();

globalThis.__zaTrace = (name, f) => function (...args) {
  try {
    const parts = args.map(__zaDumps);
    if (!parts.some((p) => p.includes('"$repr"'))) {
      const line = '{"fn":' + JSON.stringify(name) + ',"args":[' + parts.join(",") + "]}";
      if (!seen.has(line) && seen.size < 100000) {
        seen.add(line);
        appendFileSync(OUT, line + "\n");
      }
    }
  } catch {}
  return f.apply(this, args);
};

if (OUT) register(new URL("./trace_hooks.mjs", import.meta.url), import.meta.url);
