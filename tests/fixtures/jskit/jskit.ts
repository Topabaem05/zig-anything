// jskit: a small TypeScript module used as an "original" in zig-anything tests.

export function clamp(x: number, lo: number, hi: number): number {
  if (lo > hi) throw new RangeError("lo > hi");
  return Math.min(Math.max(x, lo), hi);
}

/** Integer part of a / b. */
export function safeDiv(a: number, b: number): number {
  if (b === 0) throw new RangeError("division by zero");
  return Math.trunc(a / b);
}

/** Length in UTF-16 code units, like String.prototype.length. */
export function utf16Length(s: string): number {
  return s.length;
}

export function words(s: string): string[] {
  return s.split(/\s+/).filter(Boolean);
}

export function sum(xs: number[]): number {
  return xs.reduce((a, b) => a + b, 0);
}
