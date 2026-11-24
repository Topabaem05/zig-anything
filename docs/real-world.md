# Real-world ports

Two standard library modules are ported all the way. For both, an e2e test copies the original in place
and verifies it again from scratch (`zig build e2e-python`, `zig build e2e-ruby`).
Measurement environment: Linux x86_64, Python 3.13.18, Ruby 3.3.6, Zig 0.17.1, 2026-11-23.

## CPython `colorsys` (Python → Zig)

* Original: `Lib/colorsys.py`, 6 functions (`rgb_to_yiq`, `yiq_to_rgb`, `rgb_to_hls`,
  `hls_to_rgb`, `rgb_to_hsv`, `hsv_to_rgb`). Port: `tests/fixtures/colorsys/port.zig`.
* Recording: 1176 generated cases + 6 error path inputs = **1182/1182 match**. `gate` passes,
  `fuzz` 576 cases with 0 mismatches.
* Python rules the port had to follow:
  * Keep whether an argument is an int or a float. `max()` returns the original object, so an int input
    gives an int result (the first value of `hls_to_rgb(2, 100, -2147483648)` is an int).
  * `x / 0.0` is also a `ZeroDivisionError` (not IEEE inf).
  * Float `%` follows the sign of the divisor (`-0.25 % 1.0 == 0.75`).
  * `int(nan)` is a `ValueError`, `int(inf)` is an `OverflowError`.
  * `int(h*6.0) % 6` must be exact even for values like 1e300 (big integer remainder).
* What the tool found: the first recording had no `ZeroDivisionError` or `TypeError` cases.
  The port can return both, so the `error-paths` rule of `gate` failed. Inputs that reach those
  paths (`tests/fixtures/colorsys/inputs.jsonl`) were added, and it passed.
* Speed (per call, bridge included, mean over recorded cases from `zig-anything bench`):

  | Function | Original | Port (before bridge improvement) | Port (after) |
  |---|---:|---:|---:|
  | `rgb_to_hsv` | 477 ns | 21.3 µs | 7.6 µs |
  | `hls_to_rgb` | 564 ns | 14.1 µs | 7.8 µs |

  Verdict: **"port a bigger unit"**. One function takes a few hundred ns, so passing values as JSON on each call
  costs more than the work. This module is a case of proving behavior. For speed, port the larger code
  that calls these functions. The bridge cost itself was reduced, see "Bridge cost" below.

## Ruby `shellwords` (Ruby → Zig)

* Original: `lib/shellwords.rb`, 3 functions (`shellsplit`, `shellescape`, `shelljoin`).
  Port: `tests/fixtures/shellwords/port.zig`. The parameter types were set by hand in unit.json
  (the original has no type annotations).
* Recording: **494/494 match**, including the `ArgumentError` for an unmatched quote. `gate` passes.
* Ruby rules the port had to follow:
  * The regex `\s` covers only 6 ASCII whitespace characters (U+00A0 and U+3000 are part of a word).
  * Outside quotes, `\<char>` drops the backslash, but a backslash before a newline stays.
    This is because the substitution regex `/\\(.)/` has no `/m`, so `.` does not match a newline.
  * Inside double quotes, only `\$ \` \" \\ \<newline>` lose the backslash.
  * Escaping works per character, not per byte (`é` → `\é`).
* What the tool found:
  * The first generator corpus had no quotes or backslashes, so the error paths were not recorded.
    Shell trap strings were added to the corpus.
  * On the first `enable` attempt, `Shellwords.split` did not go to the port. A Ruby `alias` is bound
    to the original method body. The strict mode test (it must fail when the library path is removed)
    caught this, and the wrapper was fixed to wrap aliases too.
  * `String.new` creates an ASCII-8BIT string, so the result encodings were mixed. Ruby treats a binary string
    that holds only ASCII as equal to the same UTF-8 string, so the codec does the same.
* Speed: `shellsplit` original 3.0 µs, port 12.1 µs → 5.4 µs (after the bridge improvement). The verdict is the same.

## Bridge cost

Every call to the port passes the arguments and the result as JSON. On 2026-11-23 this path was measured
and reduced (decisions B1–B4). Same container, same recorded cases, the small values from `bench --min-ms 300`:

| Unit | Function | Original | Port before | Port after | Improvement |
|---|---|---:|---:|---:|---:|
| colorsys (Python) | `rgb_to_hsv` | 477 ns | 21.3 µs | 7.6 µs | 2.8× |
| colorsys (Python) | `yiq_to_rgb` | 323 ns | 13.7 µs | 7.1 µs | 1.9× |
| jskit (JS, wasm) | `safeDiv` | 97 ns | 4.1 µs | 1.4 µs | 2.8× |
| jskit (JS, wasm) | `words` | 109 ns | 3.5 µs | 1.5 µs | 2.4× |
| shellwords (Ruby) | `shellescape` | 3.6 µs | 13.0 µs | 5.4 µs | 2.4× |
| shellwords (Ruby) | `shellsplit` | 3.0 µs | 12.1 µs | 5.4 µs | 2.2× |

Measured as a single call (`rgb_to_hsv(0.2, 0.4, 0.4)` 50,000 times), the Python wrapper goes from 20.6 µs → 6.3 µs,
and the Go wrapper (`DivMod`) from 3.8 µs → 3.0 µs. The remaining Python cost is about 1.7 µs encoding, about
1.4 µs for the ctypes call, about 0.7 µs of work on the Zig side, about 1.7 µs for `json.loads` and about 0.5 µs decoding. To go lower,
a binary format instead of JSON, or a native extension per language, is needed.

Python runs slower in this container than on a typical development machine. Look at the ratios, not the absolute values.

## CPU model comparison for compute-heavy functions

2026-11-24, same container (x86_64 Emerald Rapids, AVX-512), `tune --repeat 3 --min-ms 300`.
The units are Python `mandel(n, iters)` (complex number iteration) and `isqrt_sum(n)` (integer iteration). One call does a few hundred
µs of work, so the bridge cost (a few µs) disappears in it. Every build matched the recording, 28/28.

| Optimize | CPU | Per call (geometric mean) | Vs. original |
|---|---|---:|---:|
| ReleaseFast | `x86_64_v3` | 260 µs | 56.1× |
| ReleaseFast | `x86_64_v4` | 262 µs | 55.9× |
| ReleaseFast | `x86_64_v2` | 271 µs | 54.0× |
| ReleaseFast | `baseline` | 279 µs | 52.3× |
| ReleaseFast | `native` | 279 µs | 52.9× |
| ReleaseSafe | `baseline` | 283 µs | 54.5× |
| ReleaseSafe | `x86_64_v3` | 300 µs | 49.1× |

Conclusion: for functions that do a lot of work, the port is more than 50 times faster than the original. The difference between CPU models is small, 3–7%. Zig
does floating-point operations in strict order (it does not fuse or reorder multiplications and additions), so the results match the
original, but there is less room to vectorize. `baseline` (the default) is enough for shipping. If a few percent
matter, build for `x86_64_v3` (CPUs from 2013 Haswell on). Apple Silicon is not yet measured on real hardware.

## Bridge result parsing (Python)

When a call result is a plain number, a string without escapes, true/false/null, or a tuple of numbers only, the Python wrapper
skips `json.loads`. Per call, in the same container:

| Function | Before | After |
|---|---:|---:|
| `rgb_to_hsv` (tuple) | 4.7 µs | 3.6 µs |
| `clamp` (integer) | 3.1 µs | 2.4 µs |
| `slug` (string) | 3.4 µs | 2.2 µs |
| `split_words` (list) | 3.8 µs | unchanged (JSON path) |

The same shortcut was tried for Ruby, but it made no difference (Ruby's `JSON.parse` is already fast in C).
So it was not added.

## Batch (`--batch`)

2026-11-23, same container (4 cores), ReleaseFast. All results matched the original loop.

| Workload | Original loop | Port, one call per item | Batch, 1 thread | Batch, 4 cores |
|---|---:|---:|---:|---:|
| Python `slug`, 20,000 strings | 34.9 ms | 95.1 ms (0.37×) | 17.4 ms (2.0×) | 6.7 ms (**5.2×**) |
| Ruby `shellescape`, 50,000 strings | 127.1 ms | 259.8 ms (0.49×) | 150.1 ms (0.85×) | 23.8 ms (**5.3×**) |
| JS `words`, 20,000 strings (wasm) | 8.8 ms | 38.1 ms (0.23×) | 26.6 ms (0.33×) | - |

The 1-thread batch values include the time to pass the items to Zig. The 4-core values call a batch again that
was built once. In JS, the V8 JIT already runs such small functions fast, and wasm is single-threaded, so even the batch
is slower than the original. The cost of getting the results back as JSON remains.

## Build settings and memory (`tune`)

2026-11-23, same container (x86_64 Emerald Rapids), `tune --min-ms 50`. Every combination matched the
recording (colorsys 1182/1182, jskit 866/866, textkit 100/100).

| Unit | Observation |
|---|---|
| textkit (Python) | The time per call of the 18 combinations is 5.9–10.7 µs. Measuring the same setting again varies this much. The bridge dominates. |
| jskit (JS, wasm) | ReleaseFast 2.7 µs, ReleaseSmall 3.3 µs, ReleaseSafe 4.4 µs. wasm size 999 KiB → 79 KiB (Small). |
| colorsys (Python) | Native peak 1124 B, 0.02 allocations per call (arena reuse). The `page` allocator is worse, with 1418 B and 0.04 allocations. |
| Library size | ReleaseSafe about 3.8 MiB, ReleaseFast about 1.5 MiB, ReleaseSmall about 95 KiB. |

Conclusion: for small functions, the differences between CPU models and allocators are smaller than the noise. So `tune` settles
ties within the noise toward baseline, ReleaseSafe and smp. When size matters, `--goal size` (ReleaseSmall)
clearly wins. To see speed differences, port a unit where one call does at least a few µs of work.

## Real differences caught in the fixtures

* `tcli` (app mode): with the empty file name and the very long file name that `--traps` made, the Python original
  died with a traceback. Write error handling was added to the original, and the port does the same.
* `textkit` (Python): `sum()` in Python 3.12+ adds floats with Neumaier compensated summation.
  A mutation that changes it to a simple sum is caught only in `mean`.
* `jskit` (TS): `Math.trunc(-0.5)` is `-0`, `s.length` counts UTF-16 units, and JS `\s` includes
  U+FEFF.
* `gokit` (Go): the whitespace set of `strings.Fields`; `MinInt64 / -1` wraps around without a panic;
  division by zero panics with `runtime error: integer divide by zero`.
* `TextOps` (Java): `Math.floorMod`, int addition overflow, UTF-16 palindromes, and `String.trim()`
  removes every character at or below U+0020.
