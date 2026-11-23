"""textkit: a small typed module used as an "original" in zig-anything tests."""


def slug(s: str) -> str:
    """Lower-case ASCII words joined by '-'."""
    out, word = [], []
    for ch in s:
        if ch.isascii() and ch.isalnum():
            word.append(ch.lower())
        elif word:
            out.append("".join(word))
            word = []
    if word:
        out.append("".join(word))
    return "-".join(out)


def mean(xs: list[float]) -> float:
    return sum(xs) / len(xs)


def clamp(x: int, lo: int, hi: int) -> int:
    if lo > hi:
        raise ValueError("lo > hi")
    return max(lo, min(x, hi))


def vowels(s: str) -> dict[str, int]:
    counts = {}
    for ch in s:
        if ch in "aeiouAEIOU":
            counts[ch] = counts.get(ch, 0) + 1
    return counts


def split_words(s: str, limit: int) -> list[str]:
    if limit < 0:
        raise ValueError("negative limit")
    return s.split()[:limit]
