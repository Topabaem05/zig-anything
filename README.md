# zig-anything

**앱을 Zig로 다시 쓰고, 동작이 같음을 증명한다.**

zig-anything은 기존 코드가 실제로 하는 일을 기록하고, Zig로 옮긴 코드를 그 기록과
케이스마다 대조한다. 모든 케이스가 일치하고 관문(gate)을 통과할 때만 호출자를 Zig
포트로 전환한다. 코드를 번역하지는 않는다. 옮기는 일은 사람이나 코딩 에이전트가 하고,
zig-anything은 "같은가?"에 답한다. 도구 자체도 Zig로 썼고 외부 의존이 없다.

> 이 프로젝트는 [erkamyaman/rust-anything](https://github.com/erkamyaman/rust-anything)의
> 설계 개념(record → port → check → lift)을 참조해 Zig용으로 새로 만든 것이다.
> 그 프로젝트, Zig Software Foundation과 관계가 없다.

**English summary.** zig-anything records what existing code does and checks a Zig
rewrite against that recording, case by case, before callers switch over. It works on
single functions (Python, C, TypeScript/JavaScript, Go, Ruby, Java, Kotlin, PHP) and on whole CLI or
HTTP programs. It ships as one dependency-free Zig binary with an MCP server and an
agent skill. See [docs/real-world.md](docs/real-world.md) for verified ports of
CPython's `colorsys` and Ruby's `shellwords`.

## 무엇을 할 수 있나

| 모드 | 대상 | 원본 기록 | 포트 연결 |
|---|---|---|---|
| unit | Python 모듈 함수 | Python 드라이버 | ctypes 래퍼, `enable`로 원본 파일에 연결 |
| unit | C 함수 | `zig cc`로 빌드, 호출마다 fork (크래시도 기록) | 같은 심볼의 `export fn`, 링크만 바꾸면 된다 |
| unit | TypeScript/JavaScript | Node 드라이버 (`.ts` 바로 실행) | wasm32 모듈, `enable`로 `export function` 재지정 |
| unit | Go 패키지 함수 | 생성된 Go 드라이버 | 원래 서명의 타입 있는 cgo 래퍼 `zigport` |
| unit | Ruby 모듈 함수 | Ruby 드라이버 | Fiddle 래퍼, `enable`로 별칭까지 prepend |
| unit | PHP 최상위 함수(네임스페이스 포함) | PHP 드라이버(`token_get_all` 분석) | `ext-ffi` 래퍼: 원본 대신 `require`하면 같은 함수를 선언하고, 포트를 못 실으면 원본을 `require`한다 |
| unit | Java static 메서드 | 생성된 Java 드라이버 | 원래 서명의 `zigport.ZigPort` (JNI) |
| unit | Kotlin 최상위 함수 | `kotlinc`로 컴파일, Java 드라이버(`<File>Kt` 클래스) | Java와 같은 `zigport.ZigPort` (JNI), Kotlin에서 그대로 부른다 |
| app | CLI 프로그램 | 샌드박스에서 두 번 실행 | front door → wire → lift |
| app | HTTP 서버 | 요청을 두 번 보냄 | 대상 서버를 띄워 대조 |

모든 언어 브리지의 바탕은 Zig가 내보내는 C ABI 하나(`za_call`)다.

## 설치

Zig 0.17.1이 필요하다.

```bash
zig build -Doptimize=ReleaseSafe
```

바이너리는 `zig-out/bin/zig-anything`이다. 태그를 달면 릴리스 워크플로가 Linux,
macOS, Windows(x86_64, aarch64)용 바이너리와 SHA256SUMS를 만든다. 언어별 도구가
있는지 확인한다.

```bash
zig-anything doctor
```

## 빠른 시작: 함수 단위 (unit 모드)

무엇을 옮길지 모르면 먼저 실제 작업을 프로파일한다(Python, Node, Ruby).

```bash
zig-anything profile -- python3 bench.py
```

포함 시간 순으로 이 폴더의 함수와 호출자를 보여 주고, 옮길 수 있는 함수 중 먼저 옮길 것을
고른다. 짧은 호출이 아주 많으면 `--batch`로 반복문째 옮기라고 알려 준다. 이미 컴파일된 코드나
기다리는 시간(sleep, I/O, 자식 프로세스)이 크면 포트로 줄지 않는다고 알려 준다.

1. 유닛을 만든다. 함수, 매개변수 타입, 위험 요소(I/O, 전역 상태, 비결정성)를 보여 준다.

   ```bash
   zig-anything bridge colorsys.py
   ```

2. 원본을 기록한다. 타입에 맞는 엣지 케이스(NaN, ±inf, -0, 경계 정수, Unicode 함정,
   따옴표·역슬래시)를 만들어 두 번 실행하고, 두 번 다르면 flaky로 표시한다. 오류
   경로에 닿는 입력은 `--inputs`로 더한다.

   ```bash
   zig-anything record colorsys --inputs inputs.jsonl
   ```

3. `zig/colorsys/src/port.zig`를 쓴다(사람 또는 에이전트).

4. 대조한다. 호출자가 쓰는 래퍼를 그대로 거친다.

   ```bash
   zig-anything diff colorsys
   ```

5. 관문을 통과시키고, 무작위 입력으로 더 찾고, 속도를 본다.

   ```bash
   zig-anything gate colorsys
   ```

   ```bash
   zig-anything fuzz colorsys --time 30 --keep
   ```

   ```bash
   zig-anything bench colorsys
   ```

   `bench`는 시간과 함께 메모리를 잰다. 호출당 할당 수와 포트의 네이티브 피크 바이트
   (`za_stats`), 그리고 호스트 쪽 힙(Python 바이트, Ruby 객체 수)을 보여 준다.

   빌드 설정을 고르려면 `tune`을 쓴다. 최적화 모드(ReleaseSafe/Fast/Small), CPU 모델
   (`baseline`, `native`, `x86_64_v3`, `apple_m1` 등), 할당자(`smp`, `c`, `page`)의 조합을
   모두 빌드한다. 그다음 기록과 여전히 같은 빌드만 남기고 측정한다.

   ```bash
   zig-anything tune colorsys --goal speed --apply
   ```

   `--goal memory`는 피크 메모리를, `--goal size`는 라이브러리 크기를 기준으로 고른다.
   잡음(기본 5%) 안의 차이는 동점으로 보고, 더 안전하고 이식 가능한 설정을 고른다.
   `--apply`는 선택을 unit.json의 `optimize`·`cpu`·`allocator`에 쓴다.

6. 호출자를 전환한다(Python, JS, Ruby). 되돌릴 때는 `disable`.

   ```bash
   zig-anything enable colorsys
   ```

   전환 방법: `ZIG_ANYTHING_MODE=old|shadow|new`(기본 new), 유닛별 끄기
   `ZIG_ANYTHING_UNIT_COLORSYS=original`. 이 값들은 래퍼를 불러올 때 읽는다(실행 중에
   바꿨다면 래퍼의 `refresh_config()`를 부른다). 라이브러리를 못 실으면 원본으로 돌아가고
   `ZIG_ANYTHING_FALLBACK_LOG`에 남긴다.

   작은 함수를 하나씩 부르면 브리지 비용이 일보다 크다. 그럴 때는 반복문째 옮긴다.
   `--batch 함수:매개변수`는 배치 클래스를 만든다. 항목은 한 번만 Zig로 건너가고, `run`을
   부를 때마다 모든 항목에 대해 함수를 모든 코어에서 돌린다(Python, Ruby; JS는 wasm이라 한
   스레드). 결과와 첫 번째 오류는 원래 반복문과 같다.

   ```bash
   zig-anything refresh textkit --batch slug:s
   ```

   ```python
   from textkit_zig import SlugBatch
   slugs = SlugBatch(titles).run()      # [slug(t) for t in titles]와 같다
   ```

   포트 전체를 한눈에 보려면 `zig-anything map`을 쓴다. 유닛마다 소스, 케이스, 마지막 diff,
   gate, enable 상태를 보여 주고, 아직 옮기지 않은 소스 파일과 기록 뒤에 바뀐 원본을 알려 준다.
   `map --write`는 `zig/PORT_MAP.md`를 쓰고, `map --check`는 기록이 낡았으면 실패한다(CI용).
   `zig-anything clean`은 빌드 결과물만 지운다.

7. 배포한다: `zig-anything package colorsys` → `dist/colorsys-zig/` (pip/npm 설치 가능).
   패키지는 기본으로 `baseline` CPU로 빌드한다. 그래서 같은 아키텍처의 다른 CPU에서도 돈다.
   다른 모델은 `--cpu x86_64_v3`처럼 준다.

`zig-anything go colorsys.py`는 1, 2, 4, 5, 6을 묶고, 포트가 덜 됐으면
`TASK.md`를 써서 멈추거나 `--agent claude|codex|gemini|opencode`로 에이전트를 돌린다.

## 빠른 시작: 프로그램 전체 (app 모드)

```bash
zig-anything app record --inputs inputs.jsonl --traps -- python3 tcli.py
```

```bash
zig-anything app front-door -- python3 tcli.py
```

front door는 처음엔 모든 명령을 원본으로 넘긴다(100% fallback). `handlers.zig`에
서브커맨드를 하나씩 옮기고 표시한다.

```bash
zig-anything app wire --commands upper len
```

```bash
zig-anything app replay -- ./zig/app/zig-out/bin/app
```

모든 케이스가 일치하고 fallback이 0%가 되면 원본 없이 도는 프로그램을 만든다.

```bash
zig-anything app lift
```

HTTP 서버는 `app record --http PORT -- <서버 명령>`으로 같은 흐름을 쓴다.

### 부수효과: 이메일과 웹훅

출력이 같아도 메일을 두 번 보내는 재작성은 틀렸다. `--effects`로 그것까지 기록한다.

```bash
zig-anything app record --effects smtp,http --inputs inputs.jsonl -- python3 app.py
```

기록과 재생 동안 zig-anything이 127.0.0.1에 SMTP 서버와 HTTP 서버를 띄우고, 프로그램에
`SMTP_HOST`/`SMTP_PORT`와 `WEBHOOK_URL`로 알려 준다. 케이스마다 보낸 메시지(봉투, 헤더, 본문)와
요청(메서드, 경로, content-type, 본문)이 `effects` 파일에 남고, `app replay`가 stdout처럼
비교한다. 개수가 다르면 `effects:count`로 먼저 알려 준다(예: `smtp 1, http 1` → `smtp 2, http 1`).
HTTP 모드(`--http`)에서도 요청마다 같다. DB 상태는 아직 기록하지 않는다.

## 에이전트와 함께

```bash
zig-anything setup
```

Claude Code, Codex, Cursor, Gemini CLI, OpenCode 설정에 MCP 서버(`zig-anything mcp`)와
스킬을 등록한다. 자기 항목만 건드리고 백업을 남기며, `--remove`로 되돌린다. 저장소에는
Claude Code 플러그인 매니페스트(`.claude-plugin/`)와 스킬(`skills/zig-anything/`)이 있다.
도구 목록: [docs/tools.md](docs/tools.md).

## 기록하는 것과 하지 않는 것

* 기록한다: 반환값(정수와 실수 구분, 키 순서, NaN·-0), 오류 타입(Go는 메시지까지),
  C 크래시 신호, CLI의 stdout·stderr·종료 코드·쓴 파일, HTTP 상태·content-type·본문.
* 기록하지 않는다: 시간·메모리 성능, 동시성, 기록 범위 밖의 입력. **기록이 증명의 한계다.**
  입력이 많고 다양할수록 증명이 강해진다. `gate`는 포트가 낼 수 있는 오류마다 기록된
  케이스가 있는지 확인한다.

> [!WARNING]
> `record`, `app record`, `app replay`는 원본과 포트를 실제로 실행한다. 프로젝트 사본에서
> 시험용 데이터로 실행한다. 운영 자격 증명을 환경에 두지 않는다.

## 문서

* [실사례: colorsys, shellwords](docs/real-world.md)
* [상태와 한계](docs/STATUS.md) · [FAQ](docs/FAQ.md)
* [도구 목록 (CLI와 MCP)](docs/tools.md)
* [app 모드 기록 형식](docs/case-format.md)
* [설계 결정](docs/DECISIONS.md) · [기여 안내](CONTRIBUTING.md)

## 라이선스

Apache-2.0. [LICENSE](LICENSE)를 본다.
