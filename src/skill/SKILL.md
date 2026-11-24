---
name: zig-anything
description: Port code to Zig and prove it behaves the same. Use when the user wants to rewrite a function, module or CLI program in Zig (from Python, C, TypeScript/JavaScript, Go, Ruby or Java), speed up a hot path with Zig, or check that a Zig rewrite matches the original.
---

# zig-anything

zig-anything records what the original code does and checks a Zig port
against that recording. It does not translate code: you write the Zig, the
tool tells you whether it matches. Use the `zig-anything` MCP tools or the
CLI with the same names.

## Port functions of one file (unit mode)

0. When the user wants speed and has not said what to port, run the real
   workload first: `profile -- python3 bench.py` (Node, Ruby too). Port the
   function it picks; when it says to batch, add `--batch FN:PARAM` and
   change the caller's loop to the batch class. `map` shows every unit and
   which recordings went stale.
   For a whole repository, `analyze <folder>` gives the order: port the
   pieces in the order it lists them.
1. `bridge <file>` (optionally `--fn NAME` to pick functions). It writes
   `zig-anything/units/<unit>/unit.json`, the port project `zig/<unit>/`
   and the wrapper callers will use. Read the risks it prints.
2. `record <unit>`: runs the original on generated edge cases. Check the
   parameter types in unit.json first; fix wrong ones and run `refresh`.
   Add inputs that reach every error path with `--inputs FILE` (JSONL lines
   `{"fn": "name", "args": [...]}`).
3. Write `zig/<unit>/src/port.zig`. Keep each `pub fn` name. Reproduce the
   original exactly: NaN, infinities, -0, empty input, Unicode, integer vs
   float results, error types. Return `error.<OriginalExceptionName>` to
   raise; set the text with `zart.message(...)`. No `@ptrCast`,
   `@intFromPtr`, `unreachable` or `@panic` in port.zig.
   If the project has tests, add `--from-tests -- <test command>` to
   record: every call the tests make becomes a case. If the code reads the
   clock or random numbers (Python, JS), add `--pin-clock`, and in the port
   use zart.time(), zart.timeMs(), zart.random() and zart.randint().
4. `diff <unit>` until every case matches. Read the first mismatches; fix
   the cause, not the symptom. Never edit the recording.
5. `gate <unit>`, then `fuzz <unit> --time 30`. If fuzz finds a mismatch,
   fix it and run `fuzz --keep` so the case stays in the recording.
6. `bench <unit>`: if the verdict says the bridge costs more than the work,
   port a bigger unit instead of shipping. bench also shows allocations per
   call and the port's native peak bytes; cut allocations in port.zig by
   writing into the arena or a caller buffer instead of growing lists.
   `tune <unit> --goal speed|memory|size --apply` tries optimize modes, CPU
   models and allocators, keeps only builds that still match, and saves the
   best to unit.json. Ship packages with cpu `baseline` (the default), not
   `native`.
   When bench says the bridge costs more than the work and the caller
   loops over many items, add a batch instead: `refresh <unit> --batch
   FN:PARAM` makes `<Fn>Batch(items).run(*other_args)` (Python, JS, Ruby),
   which crosses once and runs on all cores. Change the caller's loop to it.
7. `enable <unit>` (Python, JS, Ruby) routes callers to the port with one
   marked block; `disable <unit>` removes it. For C, link `lib<unit>`.

`go <file>` runs steps 1, 2, 4, 5 and enable, and writes TASK.md when the
port needs work.

## Port a whole CLI program (app mode)

1. Write `zig-anything/inputs.jsonl`: one `{"name", "args", "stdin"?,
   "files"?}` per line, covering every subcommand and error.
2. `app record --traps -- <original command>`.
3. `app front-door -- <original command>` gives a Zig program that forwards
   everything to the original. Port subcommands one by one and mark them
   with `app wire --commands NAME`.
4. `app replay -- ./zig-out/bin/<app>` after each step.
5. `app lift` when replay passes with 0% fallback.

## Rules

* The original is the oracle. If the original has a bug, the port keeps it
  unless the user decides otherwise.
* Run record and replay on a copy of the project with test data only.
