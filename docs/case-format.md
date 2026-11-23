# 기록 형식 (whole-app, `zig-anything/app-case@1`)

`zig-anything app record`는 기록 폴더(기본값 `zig-anything/`)에 아래 파일을 쓴다.
같은 입력으로 두 번 기록하면 바이트 단위로 같은 파일이 나온다. 시각, 임시 경로,
난수는 파일에 들어가지 않는다.

```
zig-anything/
  inputs.jsonl                 입력 목록 (사용자가 쓴다. 선택)
  app.json                     기록 설정
  app-cases/<case>/case.json   케이스 메타데이터
  app-cases/<case>/stdin       stdin 바이트 (있을 때만)
  app-cases/<case>/in/<path>   샌드박스에 복사할 입력 파일
  app-cases/<case>/stdout      stdout 패턴
  app-cases/<case>/stderr      stderr 패턴
  app-cases/<case>/out/<path>  프로그램이 쓴 파일의 패턴
  replay-report.md             마지막 replay 보고서
```

## 입력: `inputs.jsonl`

한 줄에 JSON 객체 하나. `#`으로 시작하는 줄과 빈 줄은 건너뛴다.

| 필드 | 타입 | 뜻 |
|---|---|---|
| `name` | 문자열, 선택 | 케이스 이름. 없으면 `c0001`처럼 번호를 붙인다. `[A-Za-z0-9._-]` 밖의 글자는 `_`가 된다. |
| `args` | 문자열 배열 | 원본 명령 뒤에 붙일 인자. |
| `stdin` | 문자열, 선택 | stdin으로 보낼 내용. 없으면 stdin은 `/dev/null`이다. |
| `env` | `"KEY=VALUE"` 배열, 선택 | 이 케이스에만 더할 환경 변수. |
| `files` | `[경로, 내용]` 배열, 선택 | 실행 전에 샌드박스에 만들 파일. |

```json
{"name":"copy","args":["copy","in.txt","out.txt"],"files":[["in.txt","line one\n"]]}
```

`--traps`를 주면 각 입력의 두 번째 인자부터 하나씩 함정 값으로 바꾼 변형을 더한다:
빈 문자열, `straße`, `İstanbul`, `ıd`, U+212A KELVIN SIGN으로 시작하는 `Kelvin`, 이모지, `-0`, `NaN`,
`1e309`, `" 42 "`, 300자 문자열. 이미 있는 argv와 같은 변형은 건너뛴다.

## 실행 환경

케이스마다 새 샌드박스 폴더(`$TMPDIR/za-<난수>`)를 만들고, 그 폴더를 작업 폴더로
실행한다. 환경 변수는 고정한다.

* `PATH` = 부모의 `PATH`
* `HOME` = 샌드박스 폴더
* `LANG` = `LC_ALL` = `C.UTF-8`, `TZ` = `UTC`, `TERM` = `dumb`
* 그 위에 `--env`로 준 값, 그 위에 케이스의 `env`

원본 명령의 인자 가운데 실제 파일을 가리키는 상대 경로는 절대 경로로 바꾼다
(샌드박스 안에서도 찾을 수 있도록). 그 파일들의 SHA-256을 `app.json`의
`fingerprint`에 남긴다.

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

replay는 여기 적힌 정규화기와 환경을 그대로 쓴다.

## `case.json`

| 필드 | 뜻 |
|---|---|
| `schema` | `zig-anything/app-case@1` |
| `name`, `args`, `env` | 입력에서 온 값 |
| `stdin` | `stdin` 파일이 있으면 `true` |
| `files_in` | `in/` 아래 파일 경로 목록 |
| `exit` | 종료 코드. 신호로 끝났거나 시간 초과면 `null` |
| `signal` | 신호 이름(예: `SEGV`) 또는 `null` |
| `timeout` | 시간 제한을 넘었으면 `true` |
| `flaky` | 두 번의 실행이 종료 상태, 쓴 파일 목록, 바이너리 출력에서 달랐으면 `true` |
| `stdout_binary`, `stderr_binary` | 출력을 바이트 그대로 저장·비교하면 `true` |
| `files_out` | 프로그램이 새로 쓰거나 바꾼 파일 경로 (정렬됨) |
| `files_binary` | `files_out` 가운데 바이트 그대로 비교하는 파일 |

출력에 NUL 바이트가 있거나 UTF-8이 아니면 바이너리로 본다.

## 패턴 문법

텍스트 출력은 다음 순서로 바꾼 다음 저장한다.

1. **정규형(canon)**: 줄마다 `{{`를 `{{lb}}`로, 정확히 `...`인 줄을 `{{}}...`로 바꾼다.
2. **정규화**: 샌드박스 경로를 `{{tmpdir}}`로 바꾼다. 그다음 정규화기마다 일치하는
   부분을 `{{이름}}`으로 바꾼다. 기본 정규화기는 `timestamp`, `uuid`이다.
   `--normalize epoch`, `--normalize hexaddr`, `--normalize 이름=정규식`으로 더한다.
3. **병합**: 두 번의 실행 결과가 다르면 와일드카드를 넣는다.
   * 줄 수가 같으면, 다른 줄마다 공통 앞부분과 뒷부분을 남기고 가운데를 `{{*}}`로
     바꾼다. `{{*}}`는 항상 토큰 전체를 덮는다 (`pid: 9600`/`pid: 9612` →
     `pid: {{*}}`).
   * 줄 수가 다르면, 다른 구간 전체를 `...` 한 줄로 바꾼다.

비교할 때 새 출력에도 1과 2를 똑같이 적용한 다음 패턴과 맞춘다.

* `{{*}}`: 한 줄 안에서 아무 텍스트(빈 문자열 포함)와 맞는다.
* 정확히 `...`인 줄: 0줄 이상과 맞는다.
* 나머지는 모두 글자 그대로 같아야 한다. 줄 끝 개행 유무와 `\r`도 비교한다.

1단계는 `{{*}}`나 `...` 줄을 만들지 않는다. 그래서 원본 출력에 같은 글자가
있어도 와일드카드로 오해하지 않는다.

## 정규식 문법

정규화기 정규식은 바이트 단위 백트래킹 엔진으로 돌린다.
리터럴, `.`(UTF-8 한 글자), `[abc]`, `[^a-z]`, `\d \D \w \W \s \S \b \B`,
`* + ? {m} {m,} {m,n}`(뒤에 `?`를 붙이면 lazy), `( )`, `(?: )`, `|`, `^ $`.
문자 클래스는 ASCII만 다룬다. 캡처와 역참조는 없다.

## replay 결과

`zig-anything app replay -- <명령>`은 모든 케이스를 새 명령으로 다시 돌린다.
종료 상태, stdout, stderr, 쓴 파일(경로 집합과 내용)을 비교한다.

* `replay-report.md`: 합계와 불일치 표. 시각과 샌드박스 경로를 넣지 않는다.
* `--json`: `zig-anything/replay@1` 형식을 stdout에 쓴다.
* 종료 코드: 모두 일치 0, 불일치 1, 사용법 오류·기록 없음 2.
