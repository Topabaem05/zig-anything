export async function double(x: number): Promise<number> {
  return x * 2;
}

export async function safeDiv(a: number, b: number): Promise<number> {
  if (b === 0) throw new RangeError("division by zero");
  return a / b;
}

export function plain(x: number): number {
  return x + 1;
}
