export class Stack {
  private items: string[] = [];
  private capacity: number;

  constructor(capacity: number) {
    if (!(capacity >= 1)) throw new RangeError("capacity must be at least 1");
    this.capacity = capacity;
  }

  push(item: string): number {
    if (this.items.length >= this.capacity) throw new RangeError("stack is full");
    this.items.push(item);
    return this.items.length;
  }

  pop(): string | null {
    return this.items.length ? this.items.pop()! : null;
  }

  peek(): string | null {
    return this.items.length ? this.items[this.items.length - 1] : null;
  }

  size(): number {
    return this.items.length;
  }

  static make(): Stack {
    return new Stack(8);
  }

  #helper(): number {
    return 1;
  }
}

export function half(x: number): number {
  return x / 2;
}
