# Recording format (whole-app, `zig-anything/app-case@1`)

`zig-anything app record` writes the files below to the recording folder (default `zig-anything/`).
Two recordings with the same input give byte-for-byte identical files. Timestamps, temporary paths
and random numbers do not go into the files.

```
zig-anything/
  inputs.jsonl                 input list (written by you; optional)
  app.json                     recording settings
  app-cases/<case>/case.json   case metadata
  app-cases/<case>/stdin       stdin bytes (only when present)
  app-cases/<case>/in/<path>   input files to copy into the sandbox
  app-cases/<case>/stdout      stdout pattern
  app-cases/<case>/stderr      stderr pattern
  app-cases/<case>/out/<path>  patterns of files the program wrote
  replay-report.md             last replay report
```

## Input: `inputs.jsonl`

One JSON object per line. Lines that start with `#` and empty lines are skipped.

| Field | Type | Meaning |
|---|---|---|
| `name` | string, optional | Case name. Without it, a number like `c0001` is used. Characters outside `[A-Za-z0-9._-]` become `_`. |
| `args` | array of strings | Arguments to append after the original command. |
| `stdin` | string, optional | Content to send on stdin. Without it, stdin is `/dev/null`. |
| `env` | array of `"KEY=VALUE"`, optional | Environment variables to add for this case only. |
| `files` | array of `[path, content]`, optional | Files to create in the sandbox before the run. |

```json
{"name":"copy","args":["copy","in.txt","out.txt"],"files":[["in.txt","line one\n"]]}
```

With `--traps`, each input gets variants that replace one argument at a time, from the second argument on, with a trap value:
the empty string, `straße`, `İstanbul`, `ıd`, `Kelvin` starting with U+212A KELVIN SIGN, an emoji, `-0`, `NaN`,
`1e309`, `" 42 "`, a 300-character string. A variant that equals an existing argv is skipped.

## Run environment

Each case gets a new sandbox folder (`$TMPDIR/za-<random>`) and runs with that folder as the working
folder. The environment variables are fixed.

* `PATH` = the parent's `PATH`
* `HOME` = the sandbox folder
* `LANG` = `LC_ALL` = `C.UTF-8`, `TZ` = `UTC`, `TERM` = `dumb`
* on top of that, the values given with `--env`, and on top of those, the case's `env`

Relative paths among the original command's arguments that point to real files become absolute paths
(so they are found inside the sandbox too). The SHA-256 of those files goes into the `fingerprint` of
`app.json`.

## `app.json`

```json
{
  "schema": "zig-anything/app@1",
  "command": ["python3", "tcli.py"],
  "fingerprint": [{"path": "tcli.py", "sha256": "…"}],
  "normalizers": [{"name": "timestamp", "regex": "…"}, {"name": "uuid", "regex": "…"}],
  "env": [],
  "timeout_ms": 30000
}
```

replay uses the normalizers and the environment written here as they are.

## `case.json`

| Field | Meaning |
|---|---|
| `schema` | `zig-anything/app-case@1` |
| `name`, `args`, `env` | Values from the input |
| `stdin` | `true` if a `stdin` file exists |
| `files_in` | List of file paths under `in/` |
| `exit` | Exit code. `null` if the run ended by a signal or timed out |
| `signal` | Signal name (for example `SEGV`) or `null` |
| `timeout` | `true` if the run went over the time limit |
| `flaky` | `true` if the two runs differed in exit status, list of written files, or binary output |
| `stdout_binary`, `stderr_binary` | `true` if the output is stored and compared as raw bytes |
| `files_out` | Paths of files the program created or changed (sorted) |
| `files_binary` | Files in `files_out` that are compared as raw bytes |

Output that contains a NUL byte or is not UTF-8 counts as binary.

## Pattern syntax

Text output goes through the following steps, in this order, before it is stored.

1. **Canonical form (canon)**: on each line, `{{` becomes `{{lb}}`, and a line that is exactly `...` becomes `{{}}...`.
2. **Normalization**: the sandbox path becomes `{{tmpdir}}`. Then, for each normalizer, the matching
   parts become `{{name}}`. The default normalizers are `timestamp` and `uuid`.
   Add more with `--normalize epoch`, `--normalize hexaddr`, `--normalize name=regex`.
3. **Merge**: if the two runs differ, wildcards go in.
   * If the line count is the same, each differing line keeps its common prefix and suffix, and the middle
     becomes `{{*}}`. `{{*}}` always covers whole tokens (`pid: 9600`/`pid: 9612` →
     `pid: {{*}}`).
   * If the line count differs, the whole differing range becomes a single `...` line.

On comparison, steps 1 and 2 apply to the new output in the same way, and then it is matched against the pattern.

* `{{*}}`: matches any text within one line (the empty string included).
* A line that is exactly `...`: matches 0 or more lines.
* Everything else must be the same character for character. A trailing newline at the end of a line, or its absence, and `\r` are compared too.

Step 1 does not create `{{*}}` or `...` lines. So the same characters in the original output
are not mistaken for wildcards.

## Regex syntax

Normalizer regexes run on a byte-level backtracking engine.
Literals, `.` (one UTF-8 character), `[abc]`, `[^a-z]`, `\d \D \w \W \s \S \b \B`,
`* + ? {m} {m,} {m,n}` (lazy with a trailing `?`), `( )`, `(?: )`, `|`, `^ $`.
Character classes handle ASCII only. There are no captures or backreferences.

## Replay result

`zig-anything app replay -- <command>` runs every case again with the new command.
It compares the exit status, stdout, stderr and written files (the set of paths and their contents).

* `replay-report.md`: totals and a table of mismatches. It contains no timestamps or sandbox paths.
* `--json`: writes the `zig-anything/replay@1` format to stdout.
* Exit code: 0 if all match, 1 on a mismatch, 2 on a usage error or a missing recording.
