# Status (2026-11-23)

## Verified end to end

`zig build e2e` checks each row again from scratch on every run (Linux x86_64).

| Feature | Test | Result |
|---|---|---|
| app record/replay (CLI) | Python `tcli` → Zig port, `--traps` 182 cases | 182/182; a buggy port fails only the 2 affected cases; a new recording is byte-for-byte identical |
| app front-door/wire/lift | `tcli` | 100% → 70% fallback (lift refused) → 0%, lifted 17/17 |
| app side effects | `signup.py` (CLI), `server.py` (HTTP) | email and webhooks are recorded; replay of the original passes; a rewrite that sends the email twice fails only on that case's effects |
| app HTTP | Python `http.server` → Zig TCP server | 11/11; the mutation fails only `div-neg` |
| Python unit | CPython `colorsys`, `textkit` | 1182/1182, 890/890, enable/disable/shadow/fallback, package (pip) |
| C unit | `mathx.c` | 1216/1216 (SEGV included); linking the original and the Zig library gives the same result |
| TS/JS unit | `jskit.ts` (wasm32) | 881/881, enable, package (npm) |
| Ruby unit | Ruby `shellwords` | 494/494, enable with aliases included |
| Go unit | `gokit.go` | 849/849; a Go caller uses the generated wrapper |
| Kotlin unit | `TextKit.kt` (kotlinc, JNI) | 1070/1070; a Kotlin caller uses the fast path; generics and extension functions are skipped as risks; mutation |
| PHP unit | `phpkit.php` (ext-ffi, namespaces) | 898/898; wrapper caller; falls back to the original when the library is missing; strict refuses; batch; mutation |
| Java unit | `TextOps.java` (JNI) | 842/842; a Java caller uses the generated wrapper |
| gate / fuzz / bench / report | colorsys, shellwords, gokit, textops | gate passes; it fails on a stub and on an unrecorded error path |
| bench memory / tune | colorsys, gokit, textops | bench measures time and memory in all 7 languages; `tune --apply` saves the chosen settings; for a wrong port it picks no build |
| profile | textkit (Python cProfile), jskit (Node --cpu-prof), shellwords (Ruby tracer) | picks the function inside the loop to port first and suggests `--batch`; does not pick functions in the entry script or functions without arguments |
| batch | textkit (Python), jskit (JS), shellwords (Ruby) | with 1 and N threads, results and the first error match the original loop; old mode runs the original loop |
| map / clean | colorsys | after a change to the original, `map --check` fails and shows "changed"; `build` after `clean` recovers |
| go / mcp / setup | textkit, temporary HOME | 0/890 → 890/890 → enable; MCP has 19 or more tools; setup is undone |

In every language, the suite checks that a mutation (one bug added on purpose) shows up as a mismatch in that function only.

## Only tested, or not yet tested

* GitHub Actions: the workflow exists, but in this repository the jobs fail before any step runs
  (this looks like an account or repository Actions setting). The results above come from local Linux.
* macOS: only cross-compilation is checked. The port library builds for aarch64-macos (`apple_m1`, `apple_m3`)
  and x86_64-macos (`x86_64_v3`). But no timing has been done on real Apple Silicon hardware.
  Windows: cross-compilation only; the drivers' fork and POSIX paths do not work on Windows.
* Speed per CPU: `tune` can compare x86-64 levels and `native`. In small units the difference
  is smaller than the measurement noise (the bridge dominates). In a compute-heavy unit (`mandel`), `x86_64_v3` is
  7% faster than `baseline`, and `native` is not better (docs/real-world.md). Apple Silicon is not measured on real hardware.
* No test runs `go --agent` with a real coding agent (claude/codex CLI). It is checked only with an `--agent-cmd`
  simulation.
* `enable`: Python, JS (`export function` only), Ruby. C, Go and Java switch over by linking or importing
  the wrapper.

## Known limits

* The recording is the limit of the proof. Inputs that the generator and `--inputs` do not reach are not checked.
* JSON bridge cost per call (in this container: Python about 6–8 µs, JS about 1.5 µs, Ruby about 5 µs,
  Go about 3 µs). A function that takes a few hundred ns does not get faster when ported. `bench` gives this verdict.
* C: pointer+length buffers, output arguments and structs are not supported (reported as risks).
* JS: wasm32 only, no N-API path. `export const` functions cannot be enabled.
* Go: struct, pointer and interface types, methods and generics are skipped.
* Java: object types, collections, overloads (only the first one) and varargs are skipped.
* app mode: files written outside the sandbox and database state are not recorded. For network side effects,
  `--effects` records only SMTP and HTTP (webhooks). The program must read the addresses from environment variables.
