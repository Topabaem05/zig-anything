# 상태 (2026-11-23)

## 끝까지 검증된 것

각 줄은 `zig build e2e`가 매번 처음부터 다시 확인한다(Linux x86_64).

| 기능 | 시험 | 결과 |
|---|---|---|
| app record/replay (CLI) | Python `tcli` → Zig 포트, `--traps` 182케이스 | 182/182, 버그 포트는 해당 2케이스만 실패, 재기록이 바이트 단위로 같음 |
| app front-door/wire/lift | `tcli` | 100% → 70% fallback(lift 거부) → 0%, lifted 17/17 |
| app 부수효과 | `signup.py`(CLI), `server.py`(HTTP) | 메일·웹훅 기록, 원본 재생 통과, 메일을 두 번 보내는 재작성은 해당 케이스의 effects에서만 실패 |
| app HTTP | Python `http.server` → Zig TCP 서버 | 11/11, 돌연변이는 `div-neg`만 |
| Python unit | CPython `colorsys`, `textkit` | 1182/1182, 890/890, enable/disable/shadow/fallback, package(pip) |
| C unit | `mathx.c` | 1216/1216 (SEGV 포함), 원본·Zig 라이브러리 링크 결과 같음 |
| TS/JS unit | `jskit.ts` (wasm32) | 881/881, enable, package(npm) |
| Ruby unit | Ruby `shellwords` | 494/494, 별칭 포함 enable |
| Go unit | `gokit.go` | 849/849, Go 호출자가 생성 래퍼 사용 |
| Kotlin unit | `TextKit.kt` (kotlinc, JNI) | 1070/1070, Kotlin 호출자가 빠른 경로로 사용, 제네릭·확장 함수는 risk로 건너뜀, 돌연변이 |
| PHP unit | `phpkit.php` (ext-ffi, 네임스페이스) | 898/898, 래퍼 호출자, 라이브러리 없을 때 원본으로, strict 거부, 배치, 돌연변이 |
| Java unit | `TextOps.java` (JNI) | 842/842, Java 호출자가 생성 래퍼 사용 |
| gate / fuzz / bench / report | colorsys, shellwords, gokit, textops | gate 통과, stub·미기록 오류 경로에서 실패 확인 |
| bench 메모리 / tune | colorsys, gokit, textops | 7개 언어 모두 bench가 시간과 메모리를 잼, `tune --apply`가 고른 설정을 저장, 틀린 포트는 어떤 빌드도 고르지 않음 |
| profile | textkit(Python cProfile), jskit(Node --cpu-prof), shellwords(Ruby 추적기) | 반복문 안의 함수를 먼저 옮길 것으로 고르고 `--batch`를 제안, 진입 스크립트의 함수와 인자 없는 함수는 고르지 않음 |
| batch | textkit(Python), jskit(JS), shellwords(Ruby) | 1·N 스레드 모두 원본 반복문과 결과·첫 오류가 같음, old 모드는 원본 반복문 |
| map / clean | colorsys | 원본을 바꾸면 `map --check`가 실패하고 "changed"로 표시, `clean` 뒤 `build`로 복구 |
| go / mcp / setup | textkit, 임시 HOME | 0/890 → 890/890 → enable, MCP 19개 이상 도구, setup 되돌림 |

모든 언어에서 돌연변이(일부러 넣은 버그 하나)가 그 함수에서만 불일치로 잡히는 것을 확인한다.

## 시험만 된 것, 또는 아직 안 된 것

* GitHub Actions: 워크플로는 있지만 이 저장소에서는 작업이 단계 실행 전에 실패한다(계정·저장소
  Actions 설정 문제로 보인다). 위 결과는 로컬 Linux에서 얻었다.
* macOS: 크로스 컴파일만 확인했다. 포트 라이브러리는 aarch64-macos(`apple_m1`, `apple_m3`)와
  x86_64-macos(`x86_64_v3`)로 빌드된다. 하지만 Apple Silicon 실기에서 시간을 잰 적은 없다.
  Windows: 크로스 컴파일만, 드라이버의 fork와 POSIX 경로는 Windows에서 동작하지 않는다.
* CPU별 속도: `tune`으로 x86-64 레벨과 `native`를 비교할 수 있다. 작은 유닛에서는 차이가
  측정 잡음보다 작다(브리지가 지배). 계산이 큰 유닛(`mandel`)에서는 `x86_64_v3`가 `baseline`보다
  7% 빠르고 `native`는 낫지 않았다(docs/real-world.md). Apple Silicon은 실기에서 재지 않았다.
* 실제 코딩 에이전트(claude/codex CLI)로 `go --agent`를 돌린 시험은 없다. `--agent-cmd`
  시뮬레이션으로만 확인했다.
* `enable`: Python, JS(`export function`만), Ruby. C·Go·Java는 래퍼를 링크하거나 import해서
  전환한다.

## 알려진 한계

* 기록이 증명의 한계다. 생성기와 `--inputs`가 닿지 않은 입력은 확인하지 않는다.
* 호출당 JSON 브리지 비용(이 컨테이너에서 Python 약 6~8 µs, JS 약 1.5 µs, Ruby 약 5 µs,
  Go 약 3 µs). 수백 ns짜리 함수는 옮겨도 빨라지지 않는다. `bench`가 이것을 판정한다.
* C: 포인터+길이 버퍼, 출력 인자, 구조체는 지원하지 않는다(risk로 보고).
* JS: N-API 경로 없이 wasm32만 쓴다. `export const` 함수는 enable할 수 없다.
* Go: 구조체·포인터·인터페이스 타입, 메서드, 제네릭은 건너뛴다.
* Java: 객체 타입·컬렉션·오버로드(첫 번째만)·varargs는 건너뛴다.
* app 모드: 샌드박스 밖에 쓰는 파일과 DB 상태는 기록하지 않는다. 네트워크 부수효과는
  `--effects`로 SMTP와 HTTP(웹훅)만 기록한다. 프로그램이 주소를 환경 변수에서 읽어야 한다.
