# Status (2026-11-24)

## Verified end to end

`zig build e2e` checks each row again from scratch on every run (Linux x86_64).

| Feature | Test | Result |
|---|---|---|
| app record/replay (CLI) | Python `tcli` → Zig port, `--traps` 182 cases | 182/182; a buggy port fails only the 2 affected cases; a new recording is byte-for-byte identical |
| app front-door/wire/lift | `tcli` | 100% → 70% fallback (lift refused) → 0%, lifted 17/17 |
| app package (npm CLI) | `tcli`, a Node CLI with a dependency | installed offline with `--ignore-scripts`: replay 17/17 and 3/3 through the installed command, native and with `ZIG_ANYTHING_NATIVE=0`; the packaged original (files, or the npm package it carries) answers the unwired subcommands; `--lifted` has none; only this package's command is linked; linux and win32 builds cross-compiled (not run) |
| app side effects | `signup.py` (CLI), `server.py` (HTTP) | email and webhooks are recorded; replay of the original passes; a rewrite that sends the email twice fails only on that case's effects |
| app HTTP | Python `http.server` → Zig TCP server | 11/11; the mutation fails only `div-neg` |
| HTTP front door | `httpfd` (Python http.server) | 100% fallback → 50% → 0% as routes are wired; lifted Zig server 4/4; no server left running |
| Python unit | CPython `colorsys`, `textkit` | 1182/1182, 890/890, enable/disable/shadow/fallback, package (pip) |
| C unit | `mathx.c` | 1216/1216 (SEGV included); linking the original and the Zig library gives the same result |
| TS/JS unit | `jskit.ts` (wasm32) | 881/881, enable, package (npm) |
| Ruby unit | Ruby `shellwords` | 494/494 typed (C extension) and with `ZIG_ANYTHING_TYPED=0`, enable with aliases included; edge cases (binary and Latin-1 text, big ints, NaN, symbols, errors) give the same output both ways |
| Go unit | `gokit.go` | 849/849 typed and with `ZIG_ANYTHING_TYPED=0`; a Go caller uses the generated wrapper; edge cases (big ints, NaN, invalid UTF-8, panics) give the same output both ways |
| Kotlin unit | `TextKit.kt` (kotlinc, JNI) | 1070/1070; a Kotlin caller uses the fast path; generics and extension functions are skipped as risks; mutation |
| PHP unit | `phpkit.php` (ext-ffi, namespaces; PHP 8.6) | 898/898 typed (the `za_phpkit` extension) and with `ZIG_ANYTHING_TYPED=0`; wrapper caller; falls back to the original when the library is missing; strict refuses; batch; mutation; edge cases (invalid UTF-8, `PHP_INT_MIN`, NaN, maps, errors) give the same output with the extension, without it and with typed calls off |
| PowerShell unit | `pskit.ps1` (pwsh 7.7, defaults, [OutputType], string arrays, exceptions) | 543/543; pipeline functions kept in PowerShell; gate passes; enable; mutation |
| C# unit | `TextKit.cs` (.NET 11, namespace, List, arrays, void, exceptions) | 781/781 typed and with `ZIG_ANYTHING_TYPED=0`; `ref` parameters kept in C#; gate passes; mutation; edge cases (overflow, NaN, null, lone surrogates, exceptions) give the same output both ways |
| Java unit | `TextOps.java` (JNI) | 842/842 typed and with `ZIG_ANYTHING_TYPED=0`; a Java caller uses the generated wrapper; edge cases (overflow, null, lone surrogates, errors) give the same output both ways |
| gate / fuzz / bench / report | colorsys, shellwords, gokit, textops | gate passes; it fails on a stub and on an unrecorded error path |
| bench memory / tune | colorsys, gokit, textops | bench measures time and memory in all 7 languages; `tune --apply` saves the chosen settings; for a wrong port it picks no build |
| profile | textkit (Python cProfile), jskit (Node --cpu-prof), shellwords (Ruby tracer) | picks the function inside the loop to port first and suggests `--batch`; does not pick functions in the entry script or functions without arguments |
| batch | textkit (Python), jskit (JS), shellwords (Ruby) | with 1 and N threads, results and the first error match the original loop; old mode runs the original loop |
| map / clean | colorsys | after a change to the original, `map --check` fails and shows "changed"; `build` after `clean` recovers |
| record --from-tests | textkit (unittest), jskit (node --test), shellwords (minitest) | calls the tests make (keyword arguments and error paths included) become cases; a failing test command still contributes, with a warning |
| record --pin-clock | clockkit (Python: time, random, datetime), clockjs (JS: Date, Math.random) | without pinning 19 cases are flaky; with it 0, and 41/41 and 17/17 match; a port that ignores the pinned random numbers fails |
| analyze <folder> | a small Python repo with a cycle | pieces in dependency order, the cycle as one piece, tests left out, PLAN.md and JSON |
| Go structs | `geo.go` (nested structs, errors) | 596/596; a Go caller uses `zigport.Point` |
| Kotlin nullable and collections | `Coll.kt` (Int?, String?, List, Map) | 868/868 |
| PHP shadow | phpkit | callers get the original's result; a buggy port's mismatch is logged |
| Go, Java and C shadow | gokit, textops, mathx | callers get the original's results, errors, panics and exceptions; one broken port function shows up as exactly one log line; Kotlin shares the Java generator (not run: no kotlinc) |
| app state | `stateapp` (SQLite, a data folder, a webhook, floats) | `--fresh`, `--db-reset`/`--db-dump`, `--effect-env`, `--float-tolerance`, `--float-file`: a rewrite with rounding noise passes; one that keeps a removed file or skips an insert fails only on that case |
| Python keywords and classes | `kwkit`, `stacks` | keyword-only and default parameters, `"kwargs"` inputs; `Stack` scripts 200/200, objects freed; native methods give the JSON path's answers |
| JS and Ruby classes | `jsstacks` (TS), `rbstacks` (class in a module) | `Stack` scripts 200/200 in both; enable keeps the class (`is_a?` in Ruby); defaults and arity as in the original; objects freed (also in the Node-API addon, and in a worker thread); addon and wasm objects give the same answers |
| JS async | `asynckit` | Promises and rejections, enable, shadow |
| go / mcp / setup | textkit, temporary HOME | 0/890 → 890/890 → enable; MCP has 19 or more tools; setup is undone |

In every language, the suite checks that a mutation (one bug added on purpose) shows up as a mismatch in that function only.

## Only tested, or not yet tested

* GitHub Actions: the workflow exists, but in this repository the jobs fail before any step runs
  (this looks like an account or repository Actions setting). The results above come from local Linux.
* macOS (aarch64, Apple Silicon, 2026-11-25): `zig build test` and `zig build e2e` pass for app, HTTP (with the
  HTTP front door), effects, app state, front door, agent/MCP/setup, Python, C, JS (wasm and Node-API), Go, Java,
  Ruby (system Ruby 2.6 included), C# (.NET 11), PowerShell (7.7) and, since 2026-11-26, PHP (8.6, Homebrew). Kotlin
  was not run there (no `kotlinc` on that machine). The port library also cross-compiles for x86_64-macos (`x86_64_v3`). No `tune`
  comparison of Apple Silicon CPU levels has been done yet.
  Windows: cross-compilation only; the drivers' fork and POSIX paths do not work on Windows.
* Speed per CPU: `tune` can compare x86-64 levels and `native`. In small units the difference
  is smaller than the measurement noise (the bridge dominates). In a compute-heavy unit (`mandel`), `x86_64_v3` is
  7% faster than `baseline`, and `native` is not better (docs/real-world.md). Apple Silicon is not measured on real hardware.
* No test runs `go --agent` with a real coding agent (claude/codex CLI). It is checked only with an `--agent-cmd`
  simulation.
* `enable`: Python, JS (`export function` only), Ruby. C, Go, Java and Kotlin switch over by linking or
  importing the wrapper; PHP callers require the wrapper in place of the original (PHP cannot redeclare a
  function, so there is no in-place switch).
* C#: numbers, text, arrays and lists of them call typed (`za_call_v`, 56–200 ns per call on the M5 Pro). Other types still cross as JSON (300 ns to 3 µs). There are no batches, no shadow module and no enable: callers use the `<namespace>.Zig` classes. PowerShell keeps its JSON bridge.

## Known limits

* The recording is the limit of the proof. Inputs that the generator and `--inputs` do not reach are not checked.
* JSON bridge cost per call (in this container: Python about 2–4 µs, JS about 1.5 µs, Ruby about 3–5 µs,
  Go about 3 µs). A function that takes a few hundred ns does not get faster when ported. `bench` gives this verdict.
  Go, Java, C#, Ruby and PHP now call typed (`za_call_v`, DECISIONS T1–T7) for numbers, text and lists: 35–320 ns per call on the
  M5 Pro. Structs, maps and bytes still cross as JSON. Kotlin uses the same Java wrapper, but no Kotlin run has checked it.
  Python units call the port natively (DECISIONS B6) and no longer pay this. Against rust-anything's PyO3 port of
  `words.py` on Apple M5 Pro (2026-11-24): `page_count` 27 ns per call (PyO3: 36 ns), `mean` of 1,000 floats 2.9 µs
  (6.1 µs), of 100,000 floats 0.31 ms (0.65 ms), `chunk` of 100,000 ints 2.0 ms (3.2–3.7 ms), working-set growth
  6.0 MiB (7.6 MiB). `PageCountBatch` over 200,000 items: created in 0.71 ms (1.05 ms), run in 2.2 ms (2.2 ms),
  16 MiB (16 MiB). Since 2026-11-25 batches claim guided chunks (DECISIONS T1): `MeanBatch` over 20,000 lists of
  1,000 floats on 15 threads 1.3 ms with even costs, 2.3 ms (static slices: 9.2 ms) when the last 10% cost 10 times
  more; `PageCountBatch` over 200,000 items runs in 2.0 ms. Batch threads are a parked pool (DECISIONS T4): 300 lists
  on 15 threads 40 µs (threads started per run: 115 µs). On Linux (arm64 container, 4 CPUs) the pool ran the batch
  checks, 3.6× on 4 threads, 300 runs without new threads; the Windows path is only compiled. Not measured: text-heavy functions, Linux, Windows,
  free-threaded CPython.
* C: pointer+length buffers, output arguments and structs are not supported (reported as risks).
* JS: Node also loads a Node-API addon of the port (about 29 ns per call, against 443 ns through wasm), and batches
  of number, bool and string items run there on several threads (DECISIONS N1–N5). npm packages carry addons for the
  host or, with `--napi all`, macOS and Linux on arm64 and x64; Windows and browsers use the wasm module. The Linux
  arm64 addon was loaded in a container with stub `napi_*` symbols, not run under node; linux-x64 and darwin-x64 are
  only built. `export const` functions cannot be enabled.
* Go float code: on arm64 (also ppc64, riscv64, s390x) Go fuses `x*y+z` into one FMA, and pure-Go
  `math` functions such as `Hypot` do too. A Zig port must use `@mulAdd` there to match to the last bit
  (see `tests/fixtures/gogeo/port.zig`); `diff` shows the 1-ulp mismatches if it does not.
* Go: structs with exported fields work; pointer and interface types, methods and generics are skipped.
* Java/Kotlin: boxed and nullable types, `List<T>` and `Map<String, T>` work; other object types,
  overloads (only the first one), varargs, Kotlin default arguments and generics are skipped.
* `--pin-clock`: Python (`time.time`, `time_ns`, `datetime.now/today`, `random`) and JS (`Date`,
  `Math.random`). Other clocks (`time.monotonic`, `performance.now`) and `secrets`/`crypto` are not pinned.
* `--from-tests`: Python, Ruby and JS. Arguments without an exact codec form (objects, functions) are skipped.
* app mode: project files are compared when given with `--fresh` (written, changed and removed), and database state
  when `--db-dump` prints it; files written elsewhere are not recorded. For network side effects, `--effects` records
  only SMTP and HTTP (webhooks); the program reads the addresses from environment variables (`--effect-env` names
  them).
