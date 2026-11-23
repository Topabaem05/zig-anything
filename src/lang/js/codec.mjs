// zig-anything value codec for JavaScript (JSON plus marker objects).
// Shared by the driver and by every generated wrapper.
//
// JS has one number type, so every number is written in float form
// ("3.0", "1e+21"); BigInt uses {"$int": "..."}.

const __zaLone = /[\ud800-\udbff](?![\udc00-\udfff])|(?<![\ud800-\udbff])[\udc00-\udfff]/;

function __zaNum(v) {
  if (Number.isNaN(v)) return '{"$nan":1}';
  if (v === Infinity) return '{"$inf":1}';
  if (v === -Infinity) return '{"$inf":-1}';
  if (v === 0 && 1 / v < 0) return '{"$negzero":1}';
  if (Number.isInteger(v)) return Math.abs(v) < 1e16 ? v + ".0" : v.toExponential();
  return String(v);
}

function __zaStr(s) {
  if (__zaLone.test(s)) {
    const units = [];
    for (let i = 0; i < s.length; i++) units.push(s.charCodeAt(i));
    return '{"$str16":[' + units.join(",") + "]}";
  }
  return JSON.stringify(s);
}

export function __zaDumps(v) {
  if (v === undefined) return '{"$undef":1}';
  if (v === null) return "null";
  switch (typeof v) {
    case "boolean":
      return v ? "true" : "false";
    case "number":
      return __zaNum(v);
    case "bigint":
      return '{"$int":"' + v.toString() + '"}';
    case "string":
      return __zaStr(v);
    case "function":
    case "symbol":
      return '{"$repr":' + JSON.stringify(String(v)) + "}";
  }
  if (Array.isArray(v)) {
    const parts = [];
    for (let i = 0; i < v.length; i++) parts.push(i in v ? __zaDumps(v[i]) : '{"$undef":1}');
    return "[" + parts.join(",") + "]";
  }
  if (v instanceof Uint8Array) return '{"$bytes":"' + Buffer.from(v).toString("base64") + '"}';
  if (v instanceof Map) {
    const parts = [];
    for (const [k, x] of v) parts.push("[" + __zaDumps(k) + "," + __zaDumps(x) + "]");
    return '{"$map":[' + parts.join(",") + "]}";
  }
  if (v instanceof Set) return '{"$set":[' + [...v].map(__zaDumps).join(",") + "]}";
  if (v instanceof Date) return '{"$date":' + JSON.stringify(Number.isNaN(v.getTime()) ? "Invalid Date" : v.toISOString()) + "}";
  const keys = Object.keys(v);
  if (keys.length === 1 && keys[0].startsWith("$")) {
    return '{"$map":[[' + __zaStr(keys[0]) + "," + __zaDumps(v[keys[0]]) + "]]}";
  }
  return "{" + keys.map((k) => __zaStr(k) + ":" + __zaDumps(v[k])).join(",") + "}";
}

export function __zaDec(v) {
  if (Array.isArray(v)) return v.map(__zaDec);
  if (v !== null && typeof v === "object") {
    const keys = Object.keys(v);
    if (keys.length === 1) {
      const x = v[keys[0]];
      switch (keys[0]) {
        case "$nan": return NaN;
        case "$inf": return x >= 0 ? Infinity : -Infinity;
        case "$negzero": return -0;
        case "$int": return BigInt(x);
        case "$undef": return undefined;
        case "$bytes": return new Uint8Array(Buffer.from(x, "base64"));
        case "$tuple": return x.map(__zaDec);
        case "$map": return new Map(x.map(([a, b]) => [__zaDec(a), __zaDec(b)]));
        case "$set": return new Set(x.map(__zaDec));
        case "$str16": return String.fromCharCode(...x);
        case "$date": return new Date(x);
      }
    }
    const out = {};
    for (const k of keys) out[k] = __zaDec(v[k]);
    return out;
  }
  return v;
}

export function __zaErrorType(e) {
  if (e instanceof Error) return e.constructor && e.constructor.name ? e.constructor.name : e.name;
  return "Thrown";
}
