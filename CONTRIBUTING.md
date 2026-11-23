# 기여 안내

## 준비

* Zig 0.17.1 (`build.zig.zon`의 `minimum_zig_version`)
* 종단 시험: Python 3.12+, Node 22.6+, Go 1.21+, Ruby 3.x, JDK 21+ (`zig-anything doctor`로 확인)

## 확인

```bash
zig fmt --check .
```

```bash
zig build test --summary all
```

```bash
zig build e2e
```

## 규칙

* 버그를 고치면, 고치기 전에는 실패하는 시험을 함께 넣는다.
* 단위 시험은 코드 옆(`test` 블록)에 둔다. 종단 시험은 `tests/e2e.sh`에 둔다.
* 기록 형식을 바꾸면 `docs/case-format.md`와 스키마 버전(`@1`)을 함께 바꾼다.
* 설계를 정하거나 바꾸면 `docs/DECISIONS.md`에 ID와 이유를 쓴다.
* 외부 Zig 의존을 더하지 않는다 (P3).

## 소스 구성

| 파일 | 역할 |
|---|---|
| `src/main.zig` | CLI 진입점, app 모드 옵션 해석, 명령 분배 |
| `src/tools.zig` | 명령 표 (MCP 스키마와 docs/tools.md의 원천) |
| `src/record.zig`, `src/replay.zig`, `src/runner.zig` | app 모드 기록·대조·샌드박스 실행 |
| `src/http.zig` | app 모드 HTTP 기록·대조 |
| `src/frontdoor.zig` | app front-door, wire, lift |
| `src/pattern.zig`, `src/normalize.zig`, `src/regex.zig`, `src/traps.zig`, `src/case.zig` | 출력 패턴, 정규화기, 정규식 엔진, 함정 입력, 기록 형식 |
| `src/unit.zig`, `src/unitcmd.zig` | unit 모드 파일 형식과 명령(analyze … disable) |
| `src/quality.zig` | gate, fuzz, bench, report |
| `src/agent.zig`, `src/mcp.zig` | go, setup, doctor, MCP 서버 |
| `src/package.zig` | Python·npm 패키지 |
| `src/gen.zig`, `src/value.zig` | 타입 방언과 엣지 케이스 생성기, 값 비교 |
| `src/runtime/zart.zig` | 모든 포트가 쓰는 런타임 (코덱, 디스패처, C ABI) |
| `src/scaffold.zig` | 포트 프로젝트 생성 |
| `src/lang.zig`, `src/cdecl.zig`, `src/lang_go.zig`, `src/lang_java.zig` | 언어 플러그인 |
| `src/lang/<언어>/` | 내장되는 드라이버, 코덱, 래퍼 템플릿 |
| `src/skill/SKILL.md` | 에이전트 스킬 (`skills/zig-anything/`에서 링크) |
| `tests/e2e*.sh` | 종단 시험 (`zig build e2e`, 언어별 `e2e-python` 등) |
| `tests/fixtures/` | 원본 픽스처와 Zig 포트 |

## 언어 하나 더하기

1. `src/lang/<언어>/`에 드라이버(같은 JSONL 프로토콜)와 래퍼 템플릿을 둔다.
2. `src/lang.zig`의 `Lang`, `detect`, `driverArgv`, `wrapperPath`, `writeWrapper`에 더한다.
3. 분석이 드라이버 밖에서 필요하면 `src/lang_<언어>.zig`를 만든다(C, Go, Java가 예다).
4. `tests/fixtures/`에 원본과 포트를, `tests/e2e_unit_<언어>.sh`에 돌연변이 시험을 더한다.
