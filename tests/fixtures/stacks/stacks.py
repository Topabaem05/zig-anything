"""A small stateful class, written the way Python code often is."""
from typing import Optional


class Stack:
    def __init__(self, capacity: int = 8):
        if capacity < 1:
            raise ValueError("capacity must be at least 1")
        self.items: list[str] = []
        self.capacity = capacity

    def push(self, item: str) -> int:
        if len(self.items) >= self.capacity:
            raise OverflowError("stack is full")
        self.items.append(item)
        return len(self.items)

    def pop(self) -> Optional[str]:
        return self.items.pop() if self.items else None

    def peek(self) -> Optional[str]:
        return self.items[-1] if self.items else None

    def size(self) -> int:
        return len(self.items)


def half(x: float) -> float:
    return x / 2
