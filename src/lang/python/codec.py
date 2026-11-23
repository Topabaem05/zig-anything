# zig-anything value codec for Python (JSON plus marker objects).
# Shared by the driver and by every generated wrapper. Keep it stdlib-only.
import base64 as _za_b64
import json as _za_json
import math as _za_math

_ZA_SAFE = 1 << 53


def _za_enc(v):
    if v is None or isinstance(v, bool) or isinstance(v, str):
        return v
    if isinstance(v, int):
        return {"$int": str(v)} if abs(v) > _ZA_SAFE else v
    if isinstance(v, float):
        if v != v:
            return {"$nan": 1}
        if _za_math.isinf(v):
            return {"$inf": 1 if v > 0 else -1}
        if v == 0.0 and _za_math.copysign(1.0, v) < 0:
            return {"$negzero": 1}
        return v
    if isinstance(v, (bytes, bytearray)):
        return {"$bytes": _za_b64.b64encode(bytes(v)).decode("ascii")}
    if isinstance(v, tuple):
        return {"$tuple": [_za_enc(x) for x in v]}
    if isinstance(v, list):
        return [_za_enc(x) for x in v]
    if isinstance(v, dict):
        if all(isinstance(k, str) for k in v) and not (len(v) == 1 and next(iter(v)).startswith("$")):
            return {k: _za_enc(x) for k, x in v.items()}
        return {"$map": [[_za_enc(k), _za_enc(x)] for k, x in v.items()]}
    if isinstance(v, (set, frozenset)):
        items = [_za_enc(x) for x in v]
        items.sort(key=lambda x: _za_json.dumps(x, sort_keys=True))
        return {"$set": items}
    return {"$repr": repr(v)}


def _za_dec(v):
    t = type(v)
    if t is float or t is int or t is str or t is bool or v is None:
        return v
    if t is list:
        return [_za_dec(x) for x in v]
    if t is dict:
        if len(v) == 1:
            (k, x), = v.items()
            if k == "$tuple":
                return tuple(map(_za_dec, x))
            if k == "$nan":
                return float("nan")
            if k == "$inf":
                return float("inf") if x >= 0 else float("-inf")
            if k == "$negzero":
                return -0.0
            if k == "$int":
                return int(x)
            if k == "$bytes":
                return _za_b64.b64decode(x)
            if k == "$tuple":
                return tuple(_za_dec(y) for y in x)
            if k == "$map":
                return {_za_dec(a): _za_dec(b) for a, b in x}
            if k == "$set":
                return set(_za_dec(y) for y in x)
            if k == "$undef":
                return None
        return {k: _za_dec(x) for k, x in v.items()}
    return v


# One encoder for all calls: json.dumps with options builds a new encoder
# every time, which costs more than the encoding itself.
_za_dumps = _za_json.JSONEncoder(ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode
