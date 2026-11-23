# 상태 (2026-11-23)

## 끝까지 검증된 것

각 줄은 `zig build e2e`가 매번 처음부터 다시 확인한다(Linux x86_64).

| 기능 | 시험 | 결과 |
|---|---|---|
| app record/replay (CLI) | Python `tcli` → Zig 포트, `--traps` 182케이스 | 182/182, 버그 포트는 해당 2케이스만 실패, 재기록이 바이트 단위로 같음 |
| app front-door/wire/lift | `tcli` | 100% → 70% fallback(lift 거부) → 0%, lifted 17/17 |
| app HTTP | Python `http.server` → Zig TCP 서버 | 11/11, 돌연변이는 `div-neg`만 |
| Python unit | CPython `colorsys`, `textkit` | 1182/1182, 890/890, enable/disable/shadow/fallback, package(pip) |
| C unit | `mathx.c` | 1216/1216 (SEGV 포함), 원본·Zig 라이브러리 링크 결과 같음 |
| TS/JS unit | `jskit.ts` (wasm32) | 881/881, enable, package(npm) |
| Ruby unit | Ruby `shellwords` | 494/494, 별칭 포함 enable |
| Go unit | `gokit.go` | 849/849, Go 호출자가 생성 래퍼 사용 |
| Java unit | `TextOps.java` (JNI) | 842/842, Java 호출자가 생성 래퍼 사용 |
| gate / fuzz / bench / report | colorsys, shellwords, gokit, textops | gate 통과, stub·미기록 오류 경로에서 실패 확인 |
| go / mcp / setup | textkit, 임시 HOME | 0/890 → 890/890 → enable, MCP 19개 이상 도구, setup 되돌림 |

모든 언어에서 돌연변이(일부러 넣은 버그 하나)가 그 함수에서만 불일치로 잡히는 것을 확인한다.

## 시험만 된 것, 또는 아직 안 된 것

* GitHub Actions: 워크플로는 있지만 이 저장소에서는 작업이 단계 실행 전에 실패한다(계정·저장소
  Actions 설정 문제로 보인다). 위 결과는 로컬 Linux에서 얻었다.
* macOS: 크로스 컴파일만 확인했다. Windows: 크로스 컴파일만, 드라이버의 fork와 POSIX 경로는
  Windows에서 동작하지 않는다.
* 실제 코딩 에이전트(claude/codex CLI)로 `go --agent`를 돌린 시험은 없다. `--agent-cmd`
  시뮬레이션으로만 확인했다.
* `bench`: Python, C, JS, Ruby만. Go와 Java는 아직 없다.
* `enable`: Python, JS(`export function`만), Ruby. C·Go·Java는 래퍼를 링크하거나 import해서
  전환한다.

## 알려진 한계

* 기록이 증명의 한계다. 생성기와 `--inputs`가 닿지 않은 입력은 확인하지 않는다.
* 호출당 JSON 브리지 비용(이 컨테이너에서 Python 약 6~8 µs, JS 약 1.5 µs, Ruby 약 5 µs,
  Go 약 3 µs). 수백 ns짜리 함수는 옮겨도 빨라지지 않는다. `bench`가 이것을 판정한다.
* Java 래퍼는 아직 이름으로 부르는 `za_call` 경로를 쓴다(JNI 비용이 더 크다).
* C: 포인터+길이 버퍼, 출력 인자, 구조체는 지원하지 않는다(risk로 보고).
* JS: N-API 경로 없이 wasm32만 쓴다. `export const` 함수는 enable할 수 없다.
* Go: 구조체·포인터·인터페이스 타입, 메서드, 제네릭은 건너뛴다.
* Java: 객체 타입·컬렉션·오버로드(첫 번째만)·varargs는 건너뛴다.
* app 모드: 샌드박스 밖에 쓰는 파일, 네트워크 부수효과, DB 상태는 기록하지 않는다.
