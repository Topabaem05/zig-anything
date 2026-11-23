# zig-anything

**앱을 Zig로 다시 쓰고, 동작이 같음을 증명한다.**

zig-anything은 기존 프로그램이 실제로 하는 일을 기록하고, Zig로 옮긴 프로그램을 그
기록과 대조한다. 모든 케이스가 일치할 때만 전환한다. 코드를 번역하지는 않는다.
옮기는 일은 사람이나 코딩 에이전트가 하고, zig-anything은 "같은가?"에 답한다.

> 이 프로젝트는 [erkamyaman/rust-anything](https://github.com/erkamyaman/rust-anything)의
> 설계 개념(record → port → check → lift)을 참조해 Zig용으로 새로 만든 것이다.
> 그 프로젝트, Zig Software Foundation과 관계가 없다.

**English summary.** zig-anything records what an existing program does and checks a Zig
rewrite against that recording, case by case. It is written in Zig with no dependencies.
Today it supports whole-program (CLI) mode: `app record` and `app replay`.
Function-level ports for Python, C and JS/TS are on the roadmap.

## 상태

| 단계 | 상태 |
|---|---|
| M0 골격·CI·픽스처 | 완료 |
| M1 whole-app 기록 (`app record`) | 완료 |
| M2 whole-app 대조 (`app replay`, 보고서) | 완료 |
| M3 unit 모드 핵심 (값 코덱, 엣지 케이스 생성기, C ABI 런타임) | 예정 |
| M4–M6 Python · C · TS/JS 브리지 | 예정 |
| M7 gate · fuzz · bench · report | 예정 |
| M8 `go`, MCP 서버, 에이전트 setup | 예정 |
| M9 front door · wire · lift · HTTP | 예정 |
| M10 Go · Ruby · Java | 예정 |
| M11 릴리스 · 실사례 | 예정 |

자세한 계획은 Linear 프로젝트 "zig-anything"의 마일스톤 ZA-M0 … ZA-M11에 있다.

## 설치

Zig 0.17.1이 필요하다.

```bash
zig build -Doptimize=ReleaseSafe
```

바이너리는 `zig-out/bin/zig-anything`이다. 다른 플랫폼용은 `-Dtarget=aarch64-macos`
처럼 크로스 컴파일한다.

## 빠른 시작: CLI 앱 하나 옮기기

1. 입력을 쓴다. 한 줄에 JSON 하나 (`docs/case-format.md` 참고).

   ```json
   {"name":"div-neg","args":["div","-7","2"]}
   {"name":"words","args":["words"],"stdin":"the cat and the hat\n"}
   ```

2. 원본을 기록한다. 케이스마다 두 번 실행해서, 실행마다 바뀌는 값은 와일드카드로 바꾼다.

   ```bash
   zig-anything app record --inputs inputs.jsonl --traps -- python3 tcli.py
   ```

3. Zig 포트를 쓴다 (사람 또는 에이전트).

4. 포트를 기록과 대조한다.

   ```bash
   zig-anything app replay -- ./zig-out/bin/tcli
   ```

   아래는 저장소의 `tcli` 픽스처에서 나눗셈을 일부러 틀리게 만든 포트(`tcli-bug`,
   Python `//` 대신 절삭 나눗셈)를 대조한 실제 출력이다. 두 번째 실패는 `--traps`가
   만든 케이스(`-7 // " 42 "`)에서 나왔다.

   ```
   FAIL div-neg: stdout line 1
     expected: -4
     actual:   -3
   FAIL div-neg_trap2-space: stdout line 1
     expected: -1
     actual:   0
   180/182 cases match (2 failed)
   ```

   결과는 `zig-anything/replay-report.md`에도 쓴다. `--json`이면 기계용 결과를 낸다.

## 기록하는 것

* stdout, stderr (텍스트는 패턴, 바이너리는 바이트 그대로)
* 종료 코드, 신호, 시간 초과
* 프로그램이 샌드박스 폴더에 쓴 파일
* 비결정 값: 두 번 실행해서 다른 토큰은 `{{*}}`, 줄 수가 다르면 `...`
* 정규화기: `timestamp`, `uuid` (기본), `epoch`, `hexaddr`, `--normalize 이름=정규식`
* `--traps`: Unicode(ß, İ, ı, KELVIN SIGN, 이모지), 숫자(`-0`, `NaN`, `1e309`, `" 42 "`),
  빈 값, 긴 값으로 바꾼 입력 변형

## 기록하지 않는 것

시간·메모리 성능, 동시성, 네트워크, 샌드박스 밖에 쓴 파일. 기록이 다루는 범위가
증명의 한계다. 입력을 많이, 다양하게 넣을수록 증명이 강해진다.

> [!WARNING]
> `app record`와 `app replay`는 명령을 실제로 실행한다. 프로젝트 사본에서, 시험용
> 데이터와 함께 실행한다. 운영 자격 증명을 환경에 두지 않는다.

## 문서

* [기록 형식과 패턴 문법](docs/case-format.md)
* [설계 결정](docs/DECISIONS.md)
* [기여 안내](CONTRIBUTING.md)

## 라이선스

Apache-2.0. [LICENSE](LICENSE)를 본다.
