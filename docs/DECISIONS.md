# Design decisions

Each decision has an ID, the decision and the reason. When a decision changes, do not delete the line. Add "Superseded: Dxx" instead.

## Product

* **P1. The original program is the source of truth.** The tool records and compares what the original
  actually did, not a spec or a test suite. Reason: the port must keep behavior the porter does not know
  about too (error messages, sort order, Unicode handling).
* **P2. The tool does not call a model.** A coding agent or a person writes the port code.
  zig-anything only records, compares and gates. Reason: the user keeps control of model cost and choice.
* **P3. The tool itself is written in Zig and has no external dependencies.** It uses only the standard
  library (it has its own regex engine too). Reason: a single static binary and easy cross-compilation.
* **P4. Whole-app mode comes first.** Process-level recording and matching does not depend on the language.
  Reason: it proves the first end-to-end flow fastest, and unit mode uses the same comparison engine.
* **P5. Concepts only.** zig-anything takes the design concepts (record → port → check → lift) from
  [erkamyaman/rust-anything](https://github.com/erkamyaman/rust-anything). It copies no code or docs.

## Recording (M1)

* **R1. Each case runs twice.** The parts that differ become wildcards. Reason: values that change between
  runs, such as times, pids and hash order, need no manual marking.
* **R2. A wildcard covers the whole token.** Reason: if `9600`/`9612` gave `96{{*}}`, the pattern would
  change on the next recording, and recording would not be deterministic.
* **R3. Normalizers apply before wildcards.** Reason: they reliably hide timestamps (in seconds) and uuids
  that can come out the same in both runs. The normalizer list is stored in `app.json`, so replay uses
  the same rules.
* **R4. The pattern syntax is closed under escaping.** `canon` never produces `{{*}}` or a `...`
  line. Reason: the same characters in the original output are never mistaken for wildcards.
* **R5. Sandbox and fixed environment.** Each case gets a new folder, `HOME`=sandbox, `TZ=UTC`,
  `LC_ALL=C.UTF-8`. Reason: no state leaks between runs, and written files are recorded as side effects.
* **R6. Recording files contain no times or temporary paths.** Reason: the same input gives the same
  file → recordings can go into git and be reviewed as diffs.
* **R7. File arguments of the original command become absolute paths, and their hashes are kept.** Reason:
  the command still runs inside the sandbox, and a changed original shows that the recording is stale.

## Matching (M2)

* **C1. `...` matches at the earliest position between fixed segments.** Reason: segment lengths are fixed,
  so the earliest placement is optimal and no backtracking is needed.
* **C2. Reports are deterministic.** Reason: CI artifacts can be compared.
* **C3. Exit codes 0/1/2.** 0 match, 1 mismatch, 2 usage error or no recording.

## Zig specifics

* **Z1. Every language bridge rests on one C ABI.** Zig exports the C ABI directly with `export fn`.
  Python ctypes, Go cgo and Ruby Fiddle call it. JS calls the same functions as wasm
  exports, and Java calls them through a JNI shim. (The Node N-API and Java FFM parts are superseded: L3, L6)
* **Z2. Pointer casts only in the generated `bridge.zig`.** The `port.zig` that a person or agent writes
  contains no `@ptrCast`, `@intFromPtr`, `unreachable` or `@panic`
  (a `// INFALLIBLE:` comment marks an exception). The gate checks this (M7). (The check method is superseded: U8)
* **Z3. Errors are Zig error sets.** The bridge maps error names to the original exception
  types. Reason: a panic kills the caller's process.
* **Z4. The Zig version is pinned.** 0.17.1. Reason: the standard library API changes between versions.

## Unit mode (M3–M8)

* **U1. All language drivers use the same protocol.** JSONL requests
  `{"fn","args"}` on stdin, one result line per request on stdout. Modes are analyze / original / port / bench.
  Reason: the core (generation, comparison, files) does not need to know the language.
* **U2. Lossless value codec.** Marker objects (`$nan`, `$inf`, `$negzero`, `$int`, `$bytes`,
  `$tuple`, `$str16`, ...) sit on top of JSON. Integers and floats are different values. Reason: Python prints `1` and `1.0`
  differently. JS has only one number type, so it always writes the float form.
* **U3. Errors are compared by type (the message is optional).** Exception: Go errors have no type, so they are
  compared by message. Reason: messages change easily, but caller code catches types.
* **U4. diff goes through the wrapper that callers use (strict, no fallback).** Reason: it also catches codec and error
  mapping bugs in the wrapper, and it stops a fallback from comparing the original with itself.
* **U5. Recording runs twice, and functions that differ are excluded as flaky.** Reason: nondeterministic functions are not
  reported as false mismatches.
* **U6. `port.zig` is generated once and never rewritten.** `bridge.zig`, `zart.zig` and the wrappers
  can be regenerated at any time with `refresh`.
* **U7. enable appends one marked block to the end of the original file.** disable removes only that block.
  The recording hash is computed on the original without the block. Reason: undo is exact to the byte.
* **U8. The gate checks port.zig with the Zig tokenizer.** Reason: `@ptrCast` inside comments or strings
  does not trigger it. The gate requires a recorded case for every error the port can return (this found a real
  gap in colorsys).
* **U9. bench gives an honest verdict.** When the bridge cost is larger than the work, it says "port a bigger unit".
* **U10. One tool table generates the MCP schema and docs/tools.md.** Reason: the CLI, MCP and docs
  do not drift apart.

## Per language

* **L1. C exports the same symbols with `export fn`, without JSON.** Reason: this is a true drop-in that needs
  only a relink. The original is built with `zig cc -O2 -ffp-contract=off` to prevent FMA contraction differences.
* **L2. C forks for each call.** Reason: a crash is recorded as `crash:SEGV`, and recording continues.
* **L3. JS uses wasm32 instead of N-API.** Reason: the same module works in Node and the browser, with no headers
  and no per-platform addons. `enable` can rebind only `export function` bindings.
* **L4. Ruby `install` prepends to the singleton class and wraps aliases too.** Reason: an `alias` is
  bound to the original body (`Shellwords.split`).
* **L5. The Go driver is a Go module generated for each unit.** It builds one binary that calls the original and a separate
  binary that calls the wrapper. Reason: recording works without the Zig library.
* **L6. Java uses a JNI shim instead of FFM.** Reason: FFM is a preview in JDK 21, and its API
  changed in 22. JNI is the same in all of 21+.
* **L7. Wrappers keep the original signatures (Go, Java).** Reason: callers change only the import path.
* **L8. Go and Java bench call the original and the wrapper through the same reflection path.** Go uses the generated
  `bin/bench`, Java uses `Driver bench`. Reason: both sides pay the same reflection cost, so the ratio is fair.
  Host-side memory is measured with Go `runtime.MemStats.Mallocs` and with Java per-thread allocated bytes.
* **L11. Kotlin reuses the Java bridge as is.** Top-level functions compile to static
  methods on `<package>.<File>Kt`, so once the analyzer maps Kotlin types to Java types, the wrapper, driver and JNI shim are the same.
  `kotlinc` takes a few seconds, so it does not recompile when the source hash is unchanged. Functions with defaults, varargs, generics, extensions or
  suspend, and nullable types, are reported as risks and skipped.
* **L10. The PHP wrapper is a file that you `require` in place of the original.** PHP cannot redeclare functions, so
  there is no `enable` and no shadow mode. The wrapper conditionally declares the functions in the same namespace with the same signatures (the original parameter and return
  types). When the port does not load (or in old mode), it `require`s the original.
  bench cannot hold the original and the wrapper in one process, so it starts a separate process for each side.
* **L9. The Java wrapper uses `za_call_id` too.** The JNI shim receives results in a 64 KiB buffer per thread.
  Arguments pass without a copy through `GetPrimitiveArrayCritical`. On load, it checks the function order with `za_fn_name`
  (`ZigPort.zaFastPath()`), and when the order differs, it falls back to the `za_call` path.

## App mode (M9)

* **A1. The front door starts at 100% fallback.** Subcommands are wired one at a time. Lift happens only
  when replay matches fully and fallback is 0%.
* **A3. Side effects go to local sinks (`--effects smtp,http`).** The program reads addresses from environment variables
  (`SMTP_HOST`/`SMTP_PORT`, `WEBHOOK_URL`). Reason: recording and replay receive effects the same way, without touching proxies or system
  settings. Received content becomes normalized text and goes through the same pattern machinery as stdout
  (two runs, wildcards). Arrival order is kept within each kind, and order between kinds is ignored. The Date and
  Message-ID headers change on every run, so they are dropped. Each message is stored before the response is sent. So when the program
  exits, all effects of that case are already collected.
* **A2. HTTP mode records by starting the server twice.** Reason: values that change with each server restart (pid and so on)
  become wildcards.

## Bridge cost (2026-11-23)

* **B1. Memory that each call used to allocate is reused per thread.** The zart arena resets at the start of
  each call and keeps up to 1 MiB. Reason: allocation and freeing were a large share of a small call.
  Since 2026-11-25 the limit follows the recent peak (M1 below).
* **B2. `za_call_id` is added (the ABI version stays 1; additions only).** It takes a function number, 32-bit integers only,
  an output buffer that the caller reuses, and returns a one-byte tag (`o`/`e`) + the JSON result. Reason: name comparison,
  output allocation and the `za_free` call go away, and ctypes and Fiddle can call it without argument converters.
  On first load, the wrapper checks the function order with `za_fn_name`, and when the order differs or the function is missing, it falls back to the `za_call`
  path. When the result is larger than the buffer, `za_fetch_tagged` copies it without running the call again.
* **B3. Wrappers read environment variables once, at load time.** `refresh_config()` (Ruby:
  `refresh_config!`) reads them again. Reason: reading three variables on every call (about 1.5 µs in Python) cost
  more than a whole small function. Behavior change: changing the environment at run time needs a refresh.
* **B4. Plain scalar arguments skip the codec.** Python: finite floats and ints within 2^53 go through
  `repr`, and other scalars go through a JSONEncoder built once. Ruby: a `JSON::State` built once.
  NaN, inf, big integers and containers still go through the codec as before.
* **B5. Python sends long numeric lists packed, after the JSON (2026-11-24).** A list or tuple of 8 or more items that
  are all `float` or all `int` (within int64) goes as `{"$f64"|"$i64":[offset,count]}`; the raw little-endian values
  follow the JSON after a NUL byte (JSON text never contains a raw NUL). The wrapper packs only the arguments that
  `za_packed_params(fn_index)` lists: zart computes it at compile time from the port's types (numeric slices, also
  optional). Other lists of plain scalars skip `_za_enc`, and results without a `"$` skip `_za_dec`. Reason: per-item
  JSON text cost about 250 ns per float in Python, and std.json needed 2 ms to parse a 1 MB base64 string, so base64 was
  dropped. The port gets the same values and errors as through JSON. The ABI stays version 1 (additions only); a
  library without `za_packed_params` gets plain JSON.

* **B6. Python calls the port natively, without JSON (2026-11-24).** zart generates a METH_FASTCALL entry point per
  function (`za_py_function`) that reads CPython objects straight into the port's Zig types and builds the result
  objects. The wrapper binds these built-in functions directly into the module and into `install()`ed namespaces
  while the mode is `new` (`refresh_config()` rebinds them), and it loads the port at import for that. Memory design:
  `str` and `bytes` arguments are borrowed views of the object's own buffer (no copy; PyO3's `String` copies), lists
  decode into the per-thread zart arena that each call resets and keeps (no malloc/free per call), and nothing
  passes through text. The library does not link libpython: the wrapper passes the C-API addresses from
  `ctypes.pythonapi` (`za_py_init`) and the measured `ob_type` offset. Exactness: an argument that the native entry
  cannot convert exactly as the JSON path would (bool for int, int subclasses, ints beyond int64, lone surrogates,
  other types) sends the whole call to the JSON path, so results and errors stay the same; 30,543 of 30,543
  recorded and random argument sets matched. Functions with struct, enum or `Value` arguments, or `Value`/i128
  results, keep the JSON path. Native batches (`za_py_batch_*`) decode the items once (text borrowed from the items,
  which the batch object keeps; the GIL stays held, so nothing frees them during a run), decode the other arguments
  once per run, and call the function on threads with no JSON; they need const slices and a bool or number result,
  otherwise the K6 batch is used.
* **B7. Python keyword arguments and defaults (2026-11-24).** Keyword-only parameters join the unit after the
  positional ones (`"kind": "kw"`), and parameters with a default are `"optional"`. The port always gets the full
  argument list in that order. The wrapper (and a native function, through METH_KEYWORDS and a binder in its
  `self`) binds a call with keywords or another argument count with the original's own `inspect.signature`,
  fills in the defaults, and calls the port; an invalid call raises the original's own TypeError. `--inputs` lines
  may carry `"kwargs"`: the driver binds them and the case stores the full argument list. Functions with
  keyword-only parameters stay Python wrappers in the namespace (the binding is needed on every call). `*args` and
  `**kwargs` stay a risk.
* **B8. Python classes (2026-11-24).** A public top-level class is a unit entry with `"kind": "class"`: its
  constructor's parameters and its public methods (decorated methods and methods with keyword-only or variable
  arguments stay in Python, as risks). A class case is a script: `args` = [constructor args, [[method, args], ...]],
  and `ok` = the outcome of each call (`{"ok": v}` or `{"err": {"type": name}}`) up to the first error; a constructor
  error is the case's `err`. Generated scripts have 1 to 8 calls, a quarter of them up to 32. The driver runs the
  same script against the original class and against the wrapper's proxy, so diff, gate (error paths in steps
  count), fuzz and bench need no class code. The port declares `pub const Name = struct` with `init` (an Allocator
  first gets the object's own arena, freed with it) and methods taking `self: *Name`; method arguments live only
  during the call. zart keeps objects behind handles (`za_obj_new`, `za_obj_call` by method name, `za_obj_free`,
  which calls `deinit` when the struct has one). The proxy's `__new__` gives an object of the original class in mode
  old or shadow, with the kill switch, or when the port does not load (not strict). Not yet: shadow mode for objects,
  native (non-JSON) method calls.
* **B9. JS async functions (2026-11-24).** An `async` export is a unit function with `"awaits": true` and the
  `Promise<T>` return type unwrapped to T. The port computes T synchronously; the wrapper's export is
  `async`, so callers get a Promise and a port error becomes a rejection. The driver awaits a returned Promise,
  so the recorded outcome is what it settles to (a rejection is an `err`). `install` (enable) wraps those functions
  in async functions, and shadow mode awaits the original before comparing. Generators stay a risk.
* **B10. `bridge --keep` and `--as-json` (2026-11-24).** `--keep NAME` (or `"NAME: reason"`) leaves a function in
  the original language. A TS function with type parameters is kept too, with the reason, unless every parameter is
  named with `--as-json T`: then T becomes `any` in its types and the port gets a `zart.Value`. Kept functions and
  their reasons are saved in unit.json (`kept`) and listed by `bridge` and `report`.
* **A1. App state options (2026-11-25).** `--fresh PATH` snapshots project files into every case's `in/` files (HTTP:
  into the server's sandbox at each start), so changed files are written outputs and removed ones are recorded in
  `files_removed` and compared. `--db-reset CMD` runs in the project root before each run (HTTP: each server start);
  `--db-dump CMD` runs after each case (HTTP: each request) and its output is a `db` sidecar, merged over the two
  recording runs like stdout. `--float-tolerance X` lets numbers in outputs match within X (a matching failure is
  retried after aligning numbers within the tolerance); `--float-file PATH=f32le|f64le` compares a raw float file
  value by value. `--effect-env VAR=KIND` points an app setting at a sink and implies that effect. HTTP also gets
  `--server-arg`, `--pace` (wait after each response) and `app replay --port`. All of them are saved in app.json.
* **A2. `analyze <folder>` maps dependencies and lists pitfalls (2026-11-25).** Dependencies come from the manifests
  (requirements.txt, pyproject.toml, package.json, go.mod, Gemfile, composer.json, pom.xml, build.gradle[.kts]). Each is
  looked up in `src/libmap.zig`, which names only what the Zig standard library has (checked against Zig 0.17.1) with
  a fit (good, partial, none); a dependency not in the table is `unknown`, never guessed. PLAN.md also lists, per
  language in the repository, what the language does that a port must reproduce on purpose.
* **A3. Front door: units, checks, libraries (2026-11-25).** `app wire --unit U` lets the handlers `@import("U")`
  (the unit's port.zig as a module in the front door's build.zig), after `gate U` passes (`--skip-gate` skips it).
  `app front-door` and `app wire` now build the front door and replay the recording through it, printing matches and
  fallbacks (`--no-check` skips that). `app front-door --library` writes zig/<name>/, a Zig package whose root module
  re-exports every unit's port, and checks that they compile together; the original package keeps its callers
  through the wrappers until the lift.
* **A4. `shadow`, `--json` everywhere, `package --dry-run`, `setup --no-backup` (2026-11-25).** `shadow <unit>`
  writes a drop-in module (Python, JS, Ruby) that loads the wrapper and sets shadow mode on it alone (no
  environment change): callers get the original's results, the port runs on every call, mismatches go to the
  shadow log. PHP's wrapper has shadow mode through ZIG_ANYTHING_MODE. Go, Java/Kotlin and C (2026-11-25, src/shadow_native.zig):
  Go gets a `zigshadow` package with the original's functions and type aliases; it imports the original by the path
  its go.mod gives and zigport, converts arguments to the port's types through the codec, compares results as codec
  text, errors by message and panics by kind, and returns or re-panics the original's. Java/Kotlin get
  `<Class>Shadow` in the original's package (default package too), comparing results through ZaJson and exceptions
  by type name, and rethrowing the original's exception. C gets `<unit>_shadow.c` with the original's names and a
  flags file that compiles the original with its functions renamed to `za_orig_*`; the port is dlopen'ed with
  RTLD_LOCAL so its exports do not clash, and integers, floats (NaN and -0 aware) and strings are compared. A crash
  in a C port ends the program. Commands without a JSON form of their own take `--json` too: the dispatcher captures their text output and
  prints `{"schema", "command", "exit", "lines"}`; `fuzz --json` lists the mismatches.
* **B11. JS `record --module`, `--resolve-from`, `--node-args` (2026-11-25).** Saved in unit.json, so diff, bench and
  fuzz run the same way. `--module` imports the original from built output instead of the source (analysis still
  reads the source's types). `--resolve-from DIR` registers a `node:module` resolve hook: a bare package name the
  original cannot resolve from its own folder resolves from DIR's node_modules. `--node-args` go between node and
  the driver script.
* **L9. C# units (2026-11-25).** The driver is a .NET console program built (`dotnet build`, only when an input
  changed) from Driver.cs, the original's .cs files and the generated wrapper. Analysis uses reflection, so
  parameter and return types are exact; `ref`/`out`/`params`/default values and types without a codec form stay in
  C# as risks. A method's unit name is its own name, or Class_Method when two classes share it (`owner` and `method`
  in unit.json). The wrapper `cs/<Unit>Zig.cs` declares `<namespace>.Zig.<Class>` with the original methods; it loads
  the port with NativeLibrary (ZIG_ANYTHING_LIB_<UNIT>, the app folder, or the build folder), calls `za_call_into` by
  name with the shared codec, and throws the .NET exception type named by the port's error (else
  ZaPortException_<unit>).
* **L10. PowerShell units (2026-11-25).** The driver is a `pwsh` script. It reads signatures with PowerShell's own
  parser (`param()` types, defaults, `[OutputType]`); filters, begin/process blocks, pipeline input, `[ref]` and
  `[scriptblock]` parameters stay in PowerShell as risks. A call splats the parameters by name; the outcome is the
  function's output (none: $null, one value: that value, more: a list), and errors are recorded by exception type,
  with non-terminating errors made terminating (`$ErrorActionPreference = 'Stop'`). The codec is the C# one, loaded
  with Add-Type. The wrapper `ps/<unit>_zig.ps1` redeclares each function with its original `param()` block text, so
  defaults and validation stay the same, and calls the port through a small C# bridge over `za_call_into`; `enable`
  dot-sources it at the end of the original file. Function names such as `Get-Slug` are `@"Get-Slug"` in port.zig.
* **L11. JS units also build a Node-API addon (2026-11-25).** Besides the wasm module, a JS port builds
  `lib<base>_napi` for the host from `src/napi.zig` (the only root that references `napi_*`, which node resolves when
  it loads the addon). The wrapper loads it with `process.dlopen` and calls its functions directly; they read JS
  values into the port's types and build the results. Arguments the JSON path would treat differently (lone
  surrogates, `undefined`, holes, BigInt, wrong types) and every function with integer parameters (JS numbers cross
  JSON in float form) take the wasm/JSON path, and results the JS codec decodes specially (integers beyond 2^53,
  invalid UTF-8, tuples, structs, bytes) cross as JSON through the codec: 20,866 of 20,866 recorded and random
  argument sets matched the wasm path. A call costs about 29 ns against 443 ns through wasm (Apple M5 Pro).
  `ZIG_ANYTHING_NAPI=0` or `ZIG_ANYTHING_LIB_<UNIT>` keeps the wasm module; browsers and `package` use the wasm module
  only. Batches stay on wasm.
* **A5. HTTP front door (2026-11-25).** When the recording is of a server, `app front-door` writes a Zig server for
  PORT. It starts the original on a free port of its own, behind a `sh` watchdog that stops it when the front door
  ends (replay kills the front door with SIGKILL). A request whose "METHOD /path" is wired (`app wire --routes`) is
  answered by the handler of that name in handlers.zig; any other is forwarded with `Connection: close`, and its route
  goes to ZIG_ANYTHING_FALLBACK_LOG. Stubs come from the recorded routes. `app lift` works as for CLIs: with 0%
  fallback, the lifted server answers 404 for unknown routes and does not start the original.
* **B12. JS and Ruby classes (2026-11-25).** The same scripts and object handles as Python classes (B8). JS:
  `export class` bodies are read by brace matching (constructor and public methods; static, accessor, async,
  `#private` and generic members stay in JS), the wrapper's `classProxy` keeps a handle per object over the wasm
  `za_obj_*` exports and frees it through a FinalizationRegistry, and `enable` rebinds `export class` bindings.
  Node's type stripping does not take TS parameter properties (`constructor(private x)`): record built output
  with `--module` for those. Ruby: classes are read with Ripper (top level or in modules; class methods,
  private/protected methods, setters and splat/keyword/block parameters stay in Ruby; reopened core classes such as
  `String` are skipped), `ZigAnything_<unit>::<Class>` is the proxy, and `install` prepends a module to the original
  class, so its objects keep their class (`is_a?`) and the ported methods call the port.
* **B13. Literal defaults and arity in JS and Ruby wrappers (2026-11-25).** Analysis records an optional parameter's
  default when it is a literal (numbers, strings, true/false/nil or null). The wrapper fills omitted arguments (JS:
  every `undefined` one) from it before the port is called, native and wasm paths alike. Ruby raises its own
  ArgumentError for too few or too many arguments; JS drops extra arguments as JS does. A default that is not a
  literal cannot be filled: Ruby's `install` path then runs the original, and the standalone proxy raises.
## Build settings and memory (2026-11-23)

* **T1. Build settings live in unit.json (`optimize`, `cpu`, `allocator`).** Without values, behavior is the same as
  before: ReleaseSafe for diff, gate and package, ReleaseFast for bench, the build machine's CPU, and the smp allocator.
  The allocator is set by `zart_allocator` in the generated bridge.zig. So a manual change needs a
  `refresh`, and `build` warns about it.
* **T2. `package` builds for the `baseline` CPU by default.** Reason: a `native` build can die with SIGILL on a CPU
  older than the build machine. A release must run on every CPU of the same architecture.
* **T3. zart counts allocations (`za_stats`, `za_stats_reset`; the ABI gets additions only).** A thin counter sits on top of the
  backend allocator (64-bit atomics; wasm32 is single-threaded, so plain addition).
  `za_stats_reset` empties that thread's scratch arena. Reason: the measurement pass then starts from a cold
  state, and the function's working set shows up in the peak.
* **T4. `tune` never picks a build that does not match the recording.** It measures each combination `--repeat` times
  and uses the minimum per function. A result within `--noise`% of the best score is a tie. Ties go to baseline >
  x86-64 levels > native, ReleaseSafe > ReleaseFast > ReleaseSmall, and smp > the rest, in that order.
  Reason: noise is no reason to give up portability or safety checks.

## Batches (2026-11-23)

* **K1. zart handles batches generically (`za_batch_new/run/fetch/free/len`; the ABI gets additions only).**
  It receives the items once and keeps them parsed (since 2026-11-24, K6; before, as per-element text). `run` parses the
  remaining arguments once and gives each item to the same `invoke` that a single call uses. Reason: bridge.zig does not
  change, and each item behaves exactly like a single call that the recording already verifies.
* **K2. The error is the error of the earliest item, as in a loop.** A thread stops when an earlier error appears.
  The result is 'e' + `{"index":i,"type","message"}`.
* **K3. At most one thread per 16 items, and by default as many threads as CPUs.** Reason: starting a thread costs more than
  a small batch. wasm uses one thread. Since 2026-11-24, with `threads=0` the first 512 items run on the calling thread
  and are timed; the rest gets one thread per 250 µs of estimated work, up to the CPU count. Calls are counted in
  `za_stats` once per chunk. Reason: for a 14 ns function, 15 threads took 5 ms and one thread 3 ms, and a shared atomic
  counter per call stopped the threads from scaling.
* **K4. Native ports always link libc.** Reason: Zig threads without libc are raw clones, so thread-local variables of
  a shared library loaded into a libc process (Python and so on) did not work on those threads
  (empty results). The port runs inside a libc process anyway.
* **K5. Go, Java and C have no batches.** Reason: the original rust-anything is the same. Go and Java callers can easily
  run the original on threads.
* **K6. Number batches cross packed (2026-11-24).** For a number parameter (`za_packed_scalars`), Python sends the items
  as `{"$i64"|"$f64":[0,n]}` NUL + raw values (B5), and zart keeps them as 8-byte numbers, not JSON values. After
  `za_batch_packed(h)`, a function that returns an integer (up to 64 bits) or a float answers 'q' + i64s or 'd' + f64s
  instead of 'o' + JSON; errors stay 'e' + JSON. Other languages do not call it and keep JSON results. Reason: with
  rust-anything's `page_count` over 200,000 items on Apple M5 Pro, a run took 22 ms (PyO3: 2.4–3 ms), mostly per-item
  JSON text in Zig and `json.loads` + `_za_dec` in Python; now 3.1–3.6 ms, and the working-set growth 45 → 23 MiB.

## Profiling (2026-11-23)

* **P1. `profile` uses the language's own profiler.** Python uses cProfile (with call counts), Node uses
  `--cpu-prof` (sampling, no call counts), and Ruby uses a TracePoint tracer (with call counts, slow). The helpers
  write the same JSON summary, and the Zig side decides the ranking and the suggestions.
* **P2. The function to port first is the portable function with the largest inclusive time.** It does not pick functions without arguments (there is
  nothing to record) or functions in the entry script (recording them runs the whole program).
* **P3. It suggests a batch when a function has 1000 or more calls and takes under 100 µs per call.** Node has no call counts,
  so it always suggests a batch for portable hot functions.
* **P4. Only calls into compiled code that take 50 µs or more per call count as "already compiled code".** Reason:
  small builtin calls such as `list.append` are interpreter cost, and the port removes it. Wait time (wall clock −
  CPU time) is excluded here.

## Recording from tests, pinned clocks, plans and types (2026-11-24)

* **F1. `record --from-tests` keeps only arguments.** The tracer (sitecustomize on PYTHONPATH, RUBYOPT=-r with a
  TracePoint, NODE_OPTIONS=--import with a module hook) writes each distinct call; `record` then runs the original on
  those arguments twice like any input. Reason: outcomes come from the same driver as every other case, so flaky
  results still show.
* **F2. `--pin-clock` restarts random numbers at every call.** The original gets `random.seed(0)` (Python) or the same
  MT19937 (JS) before each call, and zart restarts its copy of CPython's MT19937 at each call while `za_pin` is on.
  Reason: a case then does not depend on the order of the cases. Outside a check the port uses the real clock.
* **F3. `analyze <folder>` groups files that import each other.** Strongly connected files form one piece, pieces come in
  dependency order, and inside a level the most portable, least risky piece comes first.
* **F4. Records are a type of their own (`{x: float, y: float}`).** Go structs map to them; zart carries Zig structs as
  JSON objects with the field names, so a port declares a struct with the same field names.
* **F5. Java and Kotlin boxed types are nullable; collection elements are not.** Reason: generated null elements inside
  lists mostly test NullPointerExceptions, not the function.
* **F6. PHP shadow loads a namespace copy of the original.** The copy's namespace ends in `__za_original` (in the
  temporary folder), and `__DIR__`/`__FILE__` keep pointing at the original. Reason: PHP cannot declare a function twice.

## Batch scheduling and arena retain (2026-11-25)

* **M1. An arena keeps a decaying high-water mark of what calls used.** At each reset the mark becomes the larger
  of the bytes used since the last reset and the old mark minus 1/32; the arena keeps the mark plus 1/8, at least 1 MiB
  and at most 64 MiB. Used bytes come from the arena's nodes (`end_index`), because capacity includes the kept buffer
  and the mark could then never come down. Reason: Zig 0.17's `smp_allocator` maps every block over 32 KiB with
  `mmap` and does not cache it, so a fixed 1 MiB limit unmapped and refaulted the rest on every larger call.
  `mean` of 300,000 floats (2.4 MiB): 1.00 ms → 0.90 ms.
* **T1. Batch threads claim guided chunks from one counter.** A chunk is a quarter of each thread's share of what is
  left, at least 16 items; the caller is thread 0. Reason: equal static slices made a run wait for the slowest slice.
  With the last 10% of items 10 times more expensive (20,000 lists of floats), 15 threads took 9.2 ms static and
  2.3 ms guided; with even costs both took 1.3–1.4 ms. K2 holds: ranges are claimed in order, so every item below the
  first error runs and the lowest failing index is the error.
* **T3. Batch threads get 1 MiB stacks (`ZIG_ANYTHING_STACK_KB` changes it, at least 64).** Reason: Zig's 16 MiB default
  costs more to map per thread; a 2,000-item batch on 2 threads went from 37 µs to 28 µs. A port that recurses deeply
  in a batch can set a larger stack.
* **T5. The claim counter and the first-error index have their own cache lines.** Reason: the counter changes on every
  claim and the error index is read before every item.
* **T8. Native Python batches reset the scratch arena only for functions that take an allocator,** and the item loop
  keeps its state in locals. Reason: the other functions never touch the arena; one thread over 2,000 items went from
  17.3 µs to 13.9 µs.
* **T4. Batch threads are a persistent pool that parks at once.** Each pool thread waits on its own word (`__ulock` on
  macOS, futex on Linux, `RtlWaitOnAddress` on Windows; other targets start threads per run as before), and a run wakes
  only the threads it uses (T6). Waking costs about 0.8 µs per thread against about 4.8 µs to start one (1,024 cheap
  items: 15 threads 74 µs → 18 µs; `MeanBatch` over 300 lists of 1,000 floats on 15 threads 115 µs → 40 µs). One run
  uses the pool at a time; a run that finds it busy (another thread's run, or a run inside a pool thread) starts its own
  threads. A forked child starts a new pool. The threads live until the process ends, so a port library must not be
  unloaded after a batch ran (no supported wrapper unloads one).
* **M2. Batch memory stays between runs.** Pool threads keep their scratch arenas (M1 limits them), and each batch keeps
  one result arena per thread. Reason: a run no longer maps and faults its memory again. Cost: up to one scratch arena
  per pool thread stays mapped while the process runs.
* **T2. Only a batch's first run is a timed probe.** Each run adds the caller's own time per item to a moving average
  in the batch, and later runs with `threads=0` size their threads from it at once: n × cost / 20 µs (250 µs without
  the pool), at most the CPU count. `MeanBatch` over 3,000 lists, auto: 0.70 ms → 0.20 ms. Risk: a run whose other
  arguments make each item much dearer than in the last run starts with too few threads for that one run.
* **T7. Pool threads take the QoS class of the thread that started the pool (macOS),** and no thread is pinned to a
  core. Reason: macOS has no affinity to set; QoS decides between the Super and Performance cores, and a thread made
  with default attributes could get a lower class than the caller.
* **W1. zart reads the Windows clocks through ntdll** (`RtlGetSystemTimePrecise`, `RtlQueryPerformanceCounter`).
  Reason: `clock_gettime` does not exist there, and the runtime did not compile for Windows.

## Python batch results and the GIL (2026-11-25)

* **Y1. `run_array(*args)` returns number results as an `array.array`.** The native batch returns one bytes object
  (`'q'`/`'Q'`/`'d'` + native-endian values) and the wrapper makes the array; the JSON path uses its packed results.
  `PageCountBatch` over 200,000 items: `run` 2.1 ms, `run_array` 0.25 ms. Reason: making the int objects of a list was
  1.8 ms of the 2.2 ms. `run` keeps returning a list, as the loop does. A result that is not a number raises
  TypeError; errors are those of `run`.
* **Y2. A native batch run releases the GIL when its estimated wall time is 5 ms or more.** The items and arguments are
  decoded before, and the run touches no Python object. `release_gil=True`/`False` forces it either way. Reason: taking
  the GIL back waits for a busy thread's switch interval: with a CPU-bound Python thread, 20 runs of 1.5 ms took 140 ms
  instead of 30 ms when each released it. At 13 ms per run the cost was 2% and the other thread did twice the work.
* **Y3. Runs of one batch object take turns (a lock in the wrapper).** Reason: the port keeps one run's memory per batch,
  and once a run releases the GIL (or uses the JSON path, whose ctypes calls always release it) the GIL no longer
  orders runs. Waiting on the lock releases the GIL.

## JS batches on Node-API and npm addons (2026-11-25)

* **N1. JS batches run in the Node-API addon when the addon converts the items exactly.** The same rule as Python
  (`batchOk`: native arguments, no mutable slices, a bool or number result); the run is shared with Python
  (`BatchCore`), so JS gets the thread pool, the guided chunks, the per-batch estimate and lowest-failing-item errors.
  Results come back as one typed array (Float64Array for floats and safe integers, BigInt64Array/BigUint64Array past
  2^53, Uint8Array for bools); `run` makes the plain array with a loop (8× faster than `Array.from`), `runArray`
  returns it. Items or arguments the addon leaves to JSON make the batch (lazily) use the wasm batch, with the same
  answers: the e2e check compares a run with the addon against one without, byte for byte. M5 Pro: `mean` over 2,000
  lists of 1,000 numbers runs in 0.15 ms against 8.4 ms on wasm; over 20,000 lists, 10.3 ms on one thread, 0.79–1.05 ms
  on 15 (V8's own loop: 22 ms).
* **N2. Number arrays cross as one Float64Array.** The addon lists the `number[]` and `number` parameters (`__pack`);
  the wrapper copies a plain array of numbers into a Float64Array and the addon reads it in place
  (`napi_get_typedarray_info`). A caller's own typed array, a hole or a non-number keeps the JSON path, and the JSON
  fallback gets the plain arrays back. Reason: `napi_get_element` per number made a batch of 20 M numbers take 1.2 s
  to create (now 97 ms) and single calls with 1,000 numbers 42 µs (now 1.7 µs).
* **N3. The addon keeps the wrapper's functions per environment (napi instance data),** not in globals. Reason: a
  worker thread that loads the addon calls `init` in its own environment, and a reference from another environment
  is not valid there.
* **N4. `close()` frees a native batch's memory at once; the external value frees the rest when collected.**
* **N5. npm packages carry Node-API addons in `napi/<platform>-<arch>/`** (`package --napi`: the host by default,
  `all` for darwin-arm64, darwin-x64, linux-x64, linux-arm64, or `none`), through `-Dnapi-target`/`-Dnapi-cpu` in the
  unit's build.zig: the host's with the package's CPU model (baseline by default), the others for baseline. The wrapper loads the one for `process.platform`-`process.arch`
  and otherwise runs the wasm module. Windows is refused: its addons link against `node.lib`. A build.zig from before
  these options packages no addon and says to run `refresh`.

## Native method calls for objects (2026-11-26)

* **O1. Python: each method of a ported class whose arguments and result the native entry converts becomes a
  method descriptor (`PyDescr_NewMethod`, stable ABI) on the proxy class.** CPython passes the instance as `self`; the
  handle comes from its `_h` slot, whose offset the wrapper finds once by writing a marker object. The constructor
  (`za_py_obj_new`) and `__del__` (`za_py_obj_free`, which sets the slot to 0 so a second call does nothing) are native
  too. Keywords, another argument count or an argument the entry cannot convert exactly go to the old JSON-path
  method, so answers and errors stay the same; the e2e check runs one script both ways and compares. M5 Pro:
  `size()` 1,062 → 20 ns, `push("ab")` 1,563 → 40 ns, construction and free 1,430 → 221 ns (the original class: 25,
  49 and 175 ns).
* **O2. JS: with the Node-API addon, objects live in the addon, not in the wasm module.** The constructor ties the
  object to its JS object (`napi_wrap`), whose finalizer frees it when collected; the prototype's methods are the
  addon's functions (with a forwarder that drops extra arguments, as `fill` did), and they read the object with
  `napi_unwrap`. A call the addon does not convert takes the JSON path inside the addon (the object lives there),
  through two new wrapper functions given to `init`: `encode` (argument array → JSON) and `result` ({"ok"}/{"err"} →
  value or throw). An addon without `__classes`, or `ZIG_ANYTHING_NAPI=0`, keeps the wasm objects; the e2e check
  compares the two. M5 Pro: `size()` 268 → 44 ns, `push("ab")` 472 → 86 ns, construction 633 → 356 ns. V8 inlines the
  original's methods (about 1 ns), so only methods that do more work than a call get faster.
* **O3. Method arguments are not packed into Float64Arrays** (unlike functions, N2): a caller's own typed array
  would then cross differently from the JSON path. A `number[]` argument is read element by element.

## npm packages of a CLI front door (2026-11-26)

* **P1. The command is a JS shim that runs the native front door for `process.platform`-`process.arch` with
  `spawnSync` (stdio inherited, exit code and signal passed on).** There is no install script, so `--ignore-scripts`
  works: all builds are in the one package (darwin, static musl linux and windows, for the baseline CPU, stripped,
  340–450 KB each), not in optional per-platform packages. A platform without a build, or `ZIG_ANYTHING_NATIVE=0`,
  runs the original directly. Cost: node's startup, about 70 ms per run on the M5 Pro (the front door alone: under
  10 ms).
* **P2. The shim tells the front door where the original is (`ZIG_ANYTHING_ORIGINAL`, a JSON argv, or `none`).** The
  front door's built-in command holds absolute paths of the machine that recorded it. `app package` regenerates
  main.zig so older front doors learn the variable. On Windows, which has no exec, the front door spawns the original
  and passes on its exit code.
* **P3. The original travels inside the package.** By default these are the files of the recorded command under this
  folder (and `--include` paths), with the interpreter taken from PATH by name, or node itself. With `--original SPEC`,
  `npm pack SPEC` fetches the original npm package, which is unpacked into `original/package/`, and its dependencies
  become the package's. Reason: as a dependency, its command of the same name was linked in `node_modules/.bin` in
  place of the shim (seen with npm 7).
* **P4. `app package` replays the recording through the front door first** (as `package` needs a passing diff), unless
  `--force` is given. `--lifted` packages the lifted program, which lift has already checked, with no original.

## Typed calls for Go and Java (2026-11-26)

* **T1. One typed entry for every FFI host: `za_call_v(id, args, n, out)` with 24-byte tagged records** (null, bool,
  i64, u64, f64, UTF-8 text, UTF-16 text, lists of records, f64 or i64 lists in place). zart turns them into the JSON
  values that the host's codec text would have parsed to, with the `$int` marker past 2^53 included. The port's own
  `decode()` then runs, so conversions and error messages are those of the JSON path, which the unit test checks.
  Text that is not valid Unicode (a `$bytes` marker in JSON) returns code 3, and the host then sends the call as JSON.
* **T2. Results come back typed when they can.** These are null, bool, integers and floats up to 64 bits, valid UTF-8
  text, and lists and tuples of those (items in the call's arena). Everything else comes back as the JSON text of the
  value (code 2), and errors as the JSON of `{type, message}` (code 1). Text stays valid until the next call on the
  thread.
* **T3. The host converts a typed result exactly as its decoder converts the JSON one.** Generated code reads the
  common types directly: integers with the same range check, floats, booleans, strings, and Go tuples and slices or
  Java primitive arrays. Anything else is first turned into the value the codec's parser would have given, then
  decoded as before (Go `Dec`, Java `ZaJson.decode`). The e2e tests run edge cases with `ZIG_ANYTHING_TYPED=0` and
  without it and compare the output byte for byte. They also run `diff` both ways.
* **T4. Arguments are written into memory the host owns off the heap.** Go uses a pooled C buffer, because cgo
  forbids passing Go memory that holds Go pointers and `runtime.Pinner` allocates. Java uses a thread-local direct
  `ByteBuffer` with a generic JNI `callV`, and the C shim flattens the result into the same buffer. Java 21 has FFM
  only as a preview, so it stays on JNI. M5 Pro, per call (typed vs JSON):

  | | typed | JSON |
  | --- | ---: | ---: |
  | Go `Clamp(int, int, int)` | 52 ns | 600 ns |
  | Go `DivMod` (two results) | 55 ns | 1,083 ns |
  | Go `Words(string) []string` | 91 ns | 1,003 ns |
  | Go `Mean([]float64)`, 1,000 numbers | 1.5–2.5 µs | 103 µs |
  | Java `floorMod(int, int)` | 36 ns | 480 ns |
  | Java `countWords(String)`, 43 chars | 91 ns | 770 ns |
  | Java `cumsum(int[])`, 1,000 ints | 10 µs | 226 µs |

* **T5. C# uses the same entry through a `Marshal` delegate.** Arguments go into a thread's native buffer
  (`AllocHGlobal`, written with `Marshal.Write*`), and results are read where zart left them. The wrapper is compiled
  into the user's project, so it needs no `unsafe` code. Before using `za_call_v`, the wrapper checks that the
  library's functions are in the unit's order (`za_fn_name`); the JSON path calls by name and never needed that.
  Other result types are rebuilt as the JSON the port would have written and go through the codec's `Dec`. M5 Pro:
  `Clamp(long, long, long)` 56 ns (JSON 516 ns), `CountVowels(string)` with 43 chars 117 ns (497 ns), `Mean(double[])`
  of 1,000 numbers 2.6 µs (85 µs), `Range(int) -> List<int>` 200 ns (1.8 µs).
* **T6. Ruby and PHP make the typed call in a small C extension, not through Fiddle or FFI.** Measured on the M5 Pro,
  an empty Fiddle call costs 445 ns and `pack`/`unpack` about 130 ns each. A typed `shellescape` over Fiddle took
  2.3 µs, against 2.0 µs on JSON. Over PHP's FFI, typed `slug` and `words` were slower than JSON too. So `build` compiles
  one generic extension per unit with `zig cc`, against the headers of the `ruby` on PATH (`RbConfig`) or of
  `php-config`. It converts the host's values to records and back in C, under the GVL or in PHP's single thread. It
  gets `za_call_v` from the port library (Ruby passes the address from Fiddle; PHP `dlopen`s the library) and does not
  link against it. A Ruby miss returns its own `Miss` object, because another thread may run before the caller reads
  the reason. Without the headers, or for another Ruby or PHP than the build's, the wrappers keep the JSON path.
  PHP cannot load an extension by path from a script (`enable_dl` is off), so it is loaded with `-d extension=`, which
  the driver passes, or with php.ini. M5 Pro:

  | | extension | JSON |
  | --- | ---: | ---: |
  | Ruby `shellescape` | 218 ns | 2,041 ns |
  | Ruby `shellsplit` | 318 ns | 2,355 ns |
  | Ruby `shelljoin` (5 strings) | 262 ns | 4,676 ns |
  | PHP `clamp` | 110 ns | 686 ns |
  | PHP `slug` | 109 ns | 577 ns |
  | PHP `words` | 152 ns | 916 ns |
  | PHP `mean`, 1,000 numbers | 7.6 µs | 116 µs |

* **T7. zig-anything and the generated front doors write stdout and stderr as a stream.** `File.Writer.init` writes
  at positions it tracks itself, starting at 0. When a script sends several commands to one file (`{ a; b; } > log`),
  each command overwrote the output of the ones before it. This was found when the e2e logs lost lines. The old build
  overwrote a line written before it, and the streaming writer keeps it.
* PHP 8.6 deprecates calling `FFI::new()` statically, and the warning broke the PHP wrapper's output. The wrapper now
  calls `new` on its FFI instance.

