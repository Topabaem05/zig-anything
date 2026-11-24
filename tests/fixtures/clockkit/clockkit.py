"""Functions that read the clock and random numbers (record with --pin-clock)."""
import random
import time
from datetime import datetime


def ticket(prefix: str, digits: int) -> str:
    if digits < 0 or digits > 20:
        raise ValueError("digits out of range")
    stamp = int(time.time())
    return prefix + "-" + str(stamp) + "-" + "".join(str(random.randint(0, 9)) for _ in range(digits))


def jitter(x: float) -> float:
    return x + random.random()


def year() -> int:
    return datetime.now().year
