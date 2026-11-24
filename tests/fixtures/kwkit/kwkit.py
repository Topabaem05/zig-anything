def poly(x: float, a: float = 1.0, *, b: float = 0.0) -> float:
    return a * x + b


def clamp(x: int, lo: int = 0, hi: int = 100) -> int:
    if lo > hi:
        raise ValueError("lo > hi")
    return max(lo, min(x, hi))
