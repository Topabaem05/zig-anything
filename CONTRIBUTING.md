# Contributing

## Setup

* Zig 0.17.1 (`minimum_zig_version` in `build.zig.zon`)
* End-to-end tests: Python 3.12+, Node 22.6+, Go 1.21+, Ruby 3.x, JDK 21+ (check with `zig-anything doctor`)

## Checks

```bash
zig fmt --check .
```

```bash
zig build test --summary all
```

```bash
zig build e2e
```

## Rules

* When you fix a bug, add a test that fails before the fix.
* Put unit tests next to the code (`test` blocks). Put end-to-end tests in `tests/e2e.sh`.
* When you change the recording format, change `docs/case-format.md` and the schema version (`@1`) too.
* When you make or change a design decision, write it in `docs/DECISIONS.md` with an ID and the reason.
* Do not add external Zig dependencies (P3).

## Source layout

| File | Role |
|---|---|
| `src/main.zig` | CLI entry point, app mode option parsing, command dispatch |
| `src/tools.zig` | Command table (the source of the MCP schema and docs/tools.md) |
| `src/record.zig`, `src/replay.zig`, `src/runner.zig` | App mode recording, checking and sandboxed runs |
| `src/http.zig` | App mode HTTP recording and checking |
| `src/frontdoor.zig` | app front-door, wire, lift |
| `src/pattern.zig`, `src/normalize.zig`, `src/regex.zig`, `src/traps.zig`, `src/case.zig` | Output patterns, normalizers, regex engine, trap inputs, recording format |
| `src/unit.zig`, `src/unitcmd.zig` | Unit mode file format and commands (analyze … disable) |
| `src/quality.zig` | gate, fuzz, bench, report |
| `src/agent.zig`, `src/mcp.zig` | go, setup, doctor, MCP server |
| `src/package.zig` | Python and npm packages |
| `src/gen.zig`, `src/value.zig` | Type dialects and edge case generator, value comparison |
| `src/runtime/zart.zig` | Runtime that every port uses (codec, dispatcher, C ABI) |
| `src/scaffold.zig` | Port project generation |
| `src/lang.zig`, `src/cdecl.zig`, `src/lang_go.zig`, `src/lang_java.zig` | Language plugins |
| `src/lang/<language>/` | Embedded drivers, codecs and wrapper templates |
| `src/skill/SKILL.md` | Agent skill (linked from `skills/zig-anything/`) |
| `tests/e2e*.sh` | End-to-end tests (`zig build e2e`, per language `e2e-python` and so on) |
| `tests/fixtures/` | Original fixtures and Zig ports |

## Adding a language

1. Put a driver (same JSONL protocol) and a wrapper template in `src/lang/<language>/`.
2. Add it to `Lang`, `detect`, `driverArgv`, `wrapperPath` and `writeWrapper` in `src/lang.zig`.
3. If analysis needs to happen outside the driver, create `src/lang_<language>.zig` (C, Go and Java are examples).
4. Add the original and the port to `tests/fixtures/`, and a mutation test to `tests/e2e_unit_<language>.sh`.
