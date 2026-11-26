<img src="assets/icon.svg" width="56" height="56" alt="">

# zig-anything

**Rewrite your code in Zig, one piece at a time, and prove it still does the same thing.**
zig-anything records what your Python, C, TypeScript/JavaScript, Go, Ruby, Java, Kotlin or PHP
code does today. Then it checks every case of the Zig rewrite against that recording, and it
switches callers over only when all cases match.

[Real-world ports](docs/real-world.md) ·
[Status and limits](docs/STATUS.md) ·
[Commands and MCP tools](docs/tools.md) ·
[Design decisions](docs/DECISIONS.md) ·
[FAQ](docs/FAQ.md)

![A zig-anything session: profile, bridge, record, diff, gate, batch](assets/preview.svg)

<sub>Output of a real run on <code>tests/fixtures/textkit</code>. The last line is the
batch measurement from <a href="docs/real-world.md">docs/real-world.md</a> (4-core container).</sub>

---

## Why

A rewrite that "looks right" is not proof. zig-anything does not translate code: you or your
coding agent write the Zig. zig-anything gives you the parts an agent cannot guess reliably: what
to port first, a bridge so callers keep their API, the exact behavior the port must match, a
safe way to switch it on, and a gate that says when the port is done.

- **Proof by recording.** The original runs on generated edge cases (NaN, ±inf, -0, integer
  edges, Unicode traps, quotes and backslashes) and on your own inputs, twice, so that flaky
  results show up. Every recorded case must match before a port ships.
- **Your callers do not change.** Generated wrappers keep the original names and signatures.
  `enable` switches a Python, JS or Ruby module over with one marked block, and `disable`
  removes it byte for byte.
- **Safe to switch on.** `ZIG_ANYTHING_MODE=old|shadow|new`, a kill switch for each unit, and
  a fallback to the original when the library does not load.
- **It finds the hot loop.** `profile` runs your real workload under the language's profiler.
  `--batch` moves a whole loop into Zig on all cores, where one call per item would lose to
  the bridge cost.
- **One small binary.** The tool is written in Zig 0.17 and has no dependencies. It includes an
  MCP server and an agent skill.

> zig-anything takes the record → port → check → lift idea from
> [erkamyaman/rust-anything](https://github.com/erkamyaman/rust-anything) and builds it again
> for Zig. It is not affiliated with that project or with the Zig Software Foundation.

## Languages

| Language | Unit | Recorded by | Bridge to the Zig port |
| --- | --- | --- | --- |
| Python | module functions | Python driver | ctypes wrapper; `enable` hooks it into the original module |
| C | `.c` functions | the original built with `zig cc`, one fork per call (crashes are recorded too) | `export fn` with the original symbols: relink and you are done |
| TypeScript / JavaScript | module functions (`.ts` runs directly) | Node driver | wasm32 module; `enable` rebinds `export function`s |
| Go | package functions, structs included | generated Go driver module | typed cgo wrapper package `zigport` with the original signatures and struct types (`za_call_v` for numbers, text and lists) |
| Ruby | module functions | Ruby driver | Fiddle wrapper, plus a small C extension for typed calls when the Ruby headers are there; `enable` prepends it, aliases included |
| Java | `public static` methods | generated reflection driver | `zigport.ZigPort` with the original signatures (JNI, `za_call_v` for numbers, text and arrays) |
| Kotlin | top-level functions (nullable types, `List`, `Map`) | `kotlinc`, then the Java driver on `<File>Kt` | the same `zigport.ZigPort` (JNI), callable from Kotlin |
| PHP | top-level functions, namespaces included | PHP driver (`token_get_all`) | `ext-ffi` wrapper that you `require` in place of the original, plus the extension `za_<unit>` for typed calls when it is loaded (`-d extension=` or php.ini); shadow mode runs both |
| C# | `public static` methods of a file or folder | a .NET driver built with the sources (`dotnet build`), signatures by reflection | `<namespace>.Zig.<Class>` with the original methods, over `za_call_v` (numbers, text, arrays, lists) or `za_call_into` (NativeLibrary); port errors become .NET exceptions |
| PowerShell | functions of a `.ps1` or `.psm1` with `param()` blocks | a `pwsh` driver; signatures from the PowerShell parser | a `.ps1` that redeclares each function with its original `param()` block; `enable` dot-sources it after the original |
| Whole CLI | any program | two runs in a sandbox: stdout, stderr, exit code, written files | front door → wire → lift |
| Whole HTTP server | any server | two server runs, each request sent | replay against the new server |

Every bridge sits on one C ABI that zart, the small runtime copied into each port, exports:
`za_call_id`, `za_call_v`, `za_batch_*` and `za_stats`. Python also gets native entry points (`za_py_*`) that read CPython
objects directly, with text borrowed and no JSON in between, and JS ports also build a Node-API addon that
node calls directly (the wasm module stays the fallback and the browser build). Objects of ported classes take the
same native path in both: Python methods are method descriptors on the class, JS objects live in the addon (tied to
their JS object with `napi_wrap`), so a method call costs 20–90 ns instead of 0.3–1.6 µs. Go, Java (and Kotlin,
through the same wrapper), C#, Ruby and PHP call `za_call_v`: arguments go as an array of tagged 24-byte records (numbers, booleans, text,
lists) in a reused off-heap buffer, results come back typed, and the port's decoder sees the values the JSON text would
have parsed to, so answers and errors are the same. A call costs 35–320 ns instead of 0.5–4.7 µs. Ruby and PHP get there through a small C
extension that `build` compiles with `zig cc`. Fiddle and PHP's FFI cost more per call than the JSON they would replace. Other values (structs,
maps, bytes) stay on JSON, and so does text that is not valid Unicode. `ZIG_ANYTHING_TYPED=0` turns the typed path off.

## Installation

You need Zig 0.17.1.

```sh
zig build -Doptimize=ReleaseSafe     # zig-out/bin/zig-anything
zig-anything doctor                  # which language toolchains are available
```

Tagged releases build binaries for Linux, macOS and Windows (x86_64 and aarch64), with SHA256SUMS.

## Agent skill

```sh
zig-anything setup            # --remove undoes it
```

This registers the MCP server (`zig-anything mcp`, every command as a tool) and the workflow
skill with Claude Code, Codex, Cursor, Gemini CLI and OpenCode. It changes only its own entries
and keeps backups. The repository also ships a Claude Code plugin manifest (`.claude-plugin/`)
and the skill in `skills/zig-anything/`.

Things to ask your agent:

- *"This script is slow. Profile it with zig-anything and move the hot loop to Zig."*
- *"Port `textkit.py` to Zig with zig-anything, and do not stop until gate passes."*
- *"Bench the Zig port of `colorsys` and tell me whether to ship it."*

## Quick start: one function

```sh
zig-anything profile -- python3 bench.py         # where the time goes, what to port first
zig-anything bridge colorsys.py                  # unit.json, zig/colorsys/ and the wrapper
zig-anything record colorsys --inputs inputs.jsonl
# write zig/colorsys/src/port.zig (you or your agent)
zig-anything diff colorsys                       # every recorded case must match
zig-anything gate colorsys                       # done means this passes
zig-anything fuzz colorsys --time 30 --keep      # fresh inputs: what the recording missed
zig-anything bench colorsys                      # faster? the verdict says
zig-anything enable colorsys                     # callers now get the port
```

`zig-anything go colorsys.py` runs this whole loop. When the port still needs work, it writes
`TASK.md` and stops, or hands the work to `--agent claude|codex|gemini|opencode`.

| Step | What it does |
| --- | --- |
| `analyze <folder>` | A port plan for the whole repository: files that import each other form one piece, and pieces come in dependency order. |
| `profile` | Runs a workload under cProfile, `node --cpu-prof` or a Ruby tracer. Lists functions by inclusive time with their callers and picks the outermost portable one. Suggests `--batch` for many short calls, and flags time spent in compiled code or waiting, which a port does not shorten. |
| `bridge` | Finds portable functions and their types and reports risks (I/O, global state, nondeterminism, loose comparison). Writes the port project with stubs and the caller-facing wrapper. |
| `record` | Runs the original twice on generated and given inputs and writes `cases.jsonl`. Results whose two runs differ are marked flaky. `--from-tests -- pytest` also records every call your own test suite makes; `--pin-clock` fixes time and random numbers (Python, JS), and zart gives the port the same values. |
| `diff` | Replays every case through the same wrapper your callers use. |
| `gate` | Checks fmt, no unsafe code, no stubs, the API, tests, the build, a fresh recording, all cases matching, and a recorded case for every error the port can return. |
| `fuzz` / `bench` / `tune` | Fresh random inputs; time and memory per call; the best build settings. |
| `enable` / `disable` | Switch callers over and back. |
| `map` / `report` / `package` | Whole-port overview (`--check` fails on stale recordings); `REPORT.md` and a card for your pull request; a pip or npm package (`app package`: npm package of a CLI front door). |

## Quick start: a whole program

```sh
zig-anything app record --inputs inputs.jsonl --traps -- python3 tcli.py
zig-anything app front-door -- python3 tcli.py   # Zig program; 100% fallback at first
zig-anything app wire --commands upper len       # port handlers one subcommand at a time
zig-anything app replay -- ./zig/app/zig-out/bin/app
zig-anything app lift                            # pure Zig, once replay passes with 0% fallback
zig-anything app package --platforms all         # an npm package of the front door (or --lifted)
```

HTTP servers use the same flow with `app record --http PORT -- <server command>`.

**npm packages of a CLI.** `app package` makes `dist/<bin>-zig/`, whose command (`bin`) is a small JS shim. The shim runs
the front door built for the user's platform from `native/<platform>-<arch>/`. It builds darwin-arm64/x64, linux-x64/arm64
(static) and win32-x64/arm64 for the baseline CPU. The front door answers the wired subcommands and runs the original for
the rest. A platform without a build runs the original directly, and `ZIG_ANYTHING_NATIVE=0` forces that. The original
travels in the package: either the files of the recorded command (plus `--include` paths), or with `--original SPEC` an
npm package. `npm pack SPEC` fetches that package, the package unpacks it, and its dependencies become the package's own.
It is not a dependency, because its command of the same name would replace this one. `--lifted` packages the lifted
program with no fallback. There is no install script, so `npm install --ignore-scripts` works. The node startup adds
about 70 ms per run. The e2e test installs each kind of package offline and replays the recording through the installed
command, with the native build and without it.

**Side effects.** Two rewrites can print the same output while one of them sends the email twice.
`--effects smtp,http` starts a local SMTP sink and a webhook sink and passes them to the program
as `SMTP_HOST`/`SMTP_PORT` and `WEBHOOK_URL`. Each case records what arrived, and replay compares it:

```text
FAIL signup-ada: effects:count
  expected: smtp 1, http 1
  actual:   smtp 2, http 1
```

## Speed and memory

The bridge costs a few microseconds per call (Python about 2–4 µs, JS about 1.5 µs, Go about
3 µs). A port of a function that takes 300 ns does not get faster one call at a time.
`bench` tells you so, and a batch is the fix.

| Workload (4-core container) | Original | Port, one call per item | Batch on all cores |
| --- | ---: | ---: | ---: |
| Python `slug`, 20,000 strings | 34.9 ms | 95.1 ms | **6.7 ms (5.2×)** |
| Ruby `shellescape`, 50,000 strings | 127 ms | 260 ms | **23.8 ms (5.3×)** |
| Python `mandel` + `isqrt_sum`, a few hundred µs of work per call | — | — | **52–56× per call** |

```sh
zig-anything refresh textkit --batch slug:s
```

```python
from textkit_zig import SlugBatch
slugs = SlugBatch(titles).run()      # same as [slug(t) for t in titles], errors included
pages = PageCountBatch(totals).run_array(7)   # array.array('q'): no int object per result
```

Python batches also have `run_array(*args)`, which returns number results as an `array.array` (`'q'` or `'d'`)
instead of a list: 200,000 results in 0.25 ms instead of 2.1 ms, most of which was making int objects. Runs of one batch
object take turns; `release_gil=True` lets other Python threads run during a run, `False` never does, and the default
releases it for runs estimated at 5 ms or more (taking it back can wait for a busy thread's 5 ms switch interval).

JS batches run in the Node-API addon when it loads and the function takes numbers, bools or strings (and arrays of
them) and returns a number or bool: the items stay as native values and a run uses several threads
(`new MeanBatch(lists, { threads: 4 })`; 0, the default, picks from the measured cost). `runArray(...args)` returns a
`Float64Array`. Number arrays cross as one `Float64Array` each, single calls included. Other batches use the wasm
module on one thread, with the same results.

| JS, M5 Pro | wasm batch | Node-API batch |
| --- | ---: | ---: |
| `mean` over 2,000 lists of 1,000 numbers: create / run | 359 ms / 8.4 ms | 7.5 ms / 0.15 ms |
| `clamp` over 200,000 numbers: run / `runArray` | 28.8 ms / 30.2 ms | 0.46 ms / 0.22 ms |

- **`bench`** reports time per call, plus allocations per call and peak native bytes of the port
  (`za_stats`) and the host heap (Python bytes, Ruby and Go objects, Java bytes).
- **`tune`** builds every optimize mode × CPU model (`baseline`, `x86_64_v3`, `native`,
  `apple_m1`, …) × allocator (`smp`, `c`, `page`). It drops every build that no longer matches
  the recording, and picks the best one for `--goal speed|memory|size`. Differences within the
  noise go to the safest, most portable build.
- **`package`** builds for the `baseline` CPU, so the package runs on any CPU of that architecture. npm packages
  carry the host's Node-API addon; `--napi all` cross-builds macOS and Linux addons too (Windows uses the wasm module).

## The vocabulary

| Thing | Values |
| --- | --- |
| `ZIG_ANYTHING_MODE` | `new` (default), `old`, `shadow` (runs both and logs mismatches) |
| `ZIG_ANYTHING_UNIT_<NAME>` | `original`: kill switch for one unit |
| `ZIG_ANYTHING_STRICT=1` | never fall back to the original |
| `ZIG_ANYTHING_LIB_<NAME>` | use another build of the library |
| `ZIG_ANYTHING_SHADOW_LOG`, `ZIG_ANYTHING_FALLBACK_LOG` | where mismatches and fallbacks are logged |
| unit.json `optimize` / `cpu` / `allocator` | build settings (`tune --apply` writes them) |
| unit.json `batches` | `[{"fn": "slug", "param": "s"}]` (`--batch slug:s`) |
| Codec markers | `$nan` `$inf` `$negzero` `$int` `$bytes` `$tuple` `$map` `$set`: lossless values between every language and Zig |

## What it records, and what it cannot catch

- **Recorded:** return values (ints vs floats, key order, NaN and -0), error types (Go: messages
  too), C crash signals, a CLI's stdout, stderr, exit code and written files, HTTP status, content
  type and body, and with `--effects`, email and webhooks.
- **Not recorded:** timing, concurrency, database state, and inputs outside the recording. Code that reads the
  clock or random numbers needs `--pin-clock` (Python, JS) to record deterministically.
  **The recording is the limit of the proof.** More and more varied inputs make it stronger, and
  `gate` requires a recorded case for every error the port can return.

> [!WARNING]
> `record`, `app record` and `app replay` really run the original and the port. Run them on a
> copy of the project with test data, and keep production credentials out of the environment.

## Development

```sh
zig fmt --check .
zig build test --summary all
zig build e2e          # 13 suites: every language, app, front door, HTTP, effects, agent
```

The end-to-end suites need Python 3.12+, Node 22.6+, Go 1.21+, Ruby 3.x, JDK 21+, kotlinc and
PHP 8.1+ with ext-ffi. Each suite also runs alone, for example `zig build e2e-python` or
`zig build e2e-kotlin`. In every language, the suite checks that one injected bug is caught in
exactly the function that has it.

## Architecture

```
zig-anything (one Zig binary)
 ├── unit mode   analyze → bridge → record → diff → gate → enable
 │     ├── drivers      python · node · ruby · php · go module · java/kotlin   (record the original)
 │     ├── wrappers     ctypes · wasm · Fiddle · ext-ffi · cgo · JNI          (callers keep their API)
 │     └── zart         runtime in every port: codec, dispatch, za_call_id, batches on threads, za_stats
 ├── app mode    record → front door → wire → replay → lift   (CLI and HTTP, sandbox, effect sinks)
 └── agents      profile · go · map · mcp · setup · skill
```

## Credits

The workflow comes from [rust-anything](https://github.com/erkamyaman/rust-anything) by
[@erkamyaman](https://github.com/erkamyaman). This README follows the layout of
[dither-kit-rs](https://github.com/DeepanshuMishraa/dither-kit-rs). Zig is by the
[Zig Software Foundation](https://ziglang.org).

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
