# 기여 안내

## 준비

* Zig 0.17.1 (`build.zig.zon`의 `minimum_zig_version`)
* Python 3 (종단 시험의 원본 프로그램)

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
| `src/main.zig` | CLI 진입점, 옵션 해석 |
| `src/record.zig` | `app record` |
| `src/replay.zig` | `app replay`, 보고서 |
| `src/runner.zig` | 샌드박스 실행과 캡처 |
| `src/pattern.zig` | 정규형, 병합, 패턴 대조 |
| `src/normalize.zig` | 정규화기 |
| `src/regex.zig` | 정규식 엔진 |
| `src/traps.zig` | 함정 입력 |
| `src/case.zig` | 기록 파일 형식 |
| `tests/fixtures/tcli/` | 공통 픽스처: Python 원본, Zig 포트, 입력 |
