// Functions that read the clock and random numbers (record with --pin-clock).
export function stamp(): number {
  return Date.now();
}

export function roll(sides: number): number {
  if (sides < 1) throw new RangeError("no sides");
  return Math.floor(Math.random() * sides) + 1;
}

export function isoDay(): string {
  return new Date().toISOString().slice(0, 10);
}
