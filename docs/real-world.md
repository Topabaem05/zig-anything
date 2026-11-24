# 실사례

표준 라이브러리 모듈 두 개를 끝까지 옮겼다. 둘 다 e2e 시험이 원본을 그 자리에서
복사해 처음부터 다시 검증한다(`zig build e2e-python`, `zig build e2e-ruby`).
측정 환경: Linux x86_64, Python 3.13.18, Ruby 3.3.6, Zig 0.17.1, 2026-11-23.

## CPython `colorsys` (Python → Zig)

* 원본: `Lib/colorsys.py`, 함수 6개(`rgb_to_yiq`, `yiq_to_rgb`, `rgb_to_hls`,
  `hls_to_rgb`, `rgb_to_hsv`, `hsv_to_rgb`). 포트: `tests/fixtures/colorsys/port.zig`.
* 기록: 생성 1176케이스 + 오류 경로 입력 6개 = **1182/1182 일치**. `gate` 통과,
  `fuzz` 576케이스 불일치 0.
* 포트가 지켜야 했던 Python 규칙:
  * 인자가 int인지 float인지 유지한다. `max()`는 원래 객체를 돌려주므로 int 입력이
    int 결과를 낸다(`hls_to_rgb(2, 100, -2147483648)`의 첫 값은 int).
  * `x / 0.0`도 `ZeroDivisionError`다(IEEE inf가 아니다).
  * float `%`는 나누는 수의 부호를 따른다(`-0.25 % 1.0 == 0.75`).
  * `int(nan)`은 `ValueError`, `int(inf)`는 `OverflowError`.
  * `int(h*6.0) % 6`은 1e300 같은 값에서도 정확해야 한다(큰 정수 나머지).
* 도구가 찾은 것: 처음 기록에는 `ZeroDivisionError`와 `TypeError` 케이스가 없었다.
  포트는 둘 다 낼 수 있어서 `gate`의 `error-paths` 규칙이 실패했다. 그 경로에 닿는
  입력(`tests/fixtures/colorsys/inputs.jsonl`)을 더해 통과시켰다.
* 속도(호출당, 브리지 포함, `zig-anything bench`의 기록 케이스 평균):

  | 함수 | 원본 | 포트 (브리지 개선 전) | 포트 (개선 후) |
  |---|---:|---:|---:|
  | `rgb_to_hsv` | 477 ns | 21.3 µs | 7.6 µs |
  | `hls_to_rgb` | 564 ns | 14.1 µs | 7.8 µs |

  판정: **"port a bigger unit"**. 함수 하나가 수백 ns라서, 호출마다 값을 JSON으로 주고받는
  비용이 일보다 크다. 이 모듈은 동작 증명의 사례이고, 속도를 위해서라면 이 함수들을 부르는
  더 큰 코드를 옮겨야 한다. 브리지 비용 자체는 아래 "브리지 비용"에서 줄였다.

## Ruby `shellwords` (Ruby → Zig)

* 원본: `lib/shellwords.rb`, 함수 3개(`shellsplit`, `shellescape`, `shelljoin`).
  포트: `tests/fixtures/shellwords/port.zig`. 매개변수 타입은 unit.json에서 직접
  정했다(원본에 타입 주석이 없다).
* 기록: **494/494 일치**, 짝 없는 따옴표의 `ArgumentError` 포함. `gate` 통과.
* 포트가 지켜야 했던 Ruby 규칙:
  * 정규식 `\s`는 ASCII 공백 6개뿐이다(U+00A0, U+3000은 단어의 일부).
  * 따옴표 밖의 `\<문자>`는 역슬래시를 지우지만, 줄바꿈 앞의 역슬래시는 남는다.
    치환 정규식 `/\\(.)/`에 `/m`이 없어서 `.`이 줄바꿈과 맞지 않기 때문이다.
  * 큰따옴표 안에서는 `\$ \` \" \\ \<줄바꿈>`만 역슬래시를 잃는다.
  * 이스케이프는 바이트가 아니라 문자 단위다(`é` → `\é`).
* 도구가 찾은 것:
  * 처음 생성기 말뭉치에 따옴표·역슬래시가 없어 오류 경로가 기록되지 않았다.
    말뭉치에 shell 함정 문자열을 더했다.
  * `enable` 첫 시도에서 `Shellwords.split`이 포트로 가지 않았다. Ruby의 `alias`는
    원래 메서드 본문에 묶이기 때문이다. strict 모드 시험(라이브러리 경로를 지우면 실패해야
    한다)이 이를 잡았고, 래퍼가 별칭도 감싸도록 고쳤다.
  * `String.new`가 ASCII-8BIT 문자열을 만들어 결과 인코딩이 섞였다. Ruby에서 ASCII만
    든 binary 문자열은 같은 UTF-8 문자열과 같다고 보므로 코덱도 그렇게 정했다.
* 속도: `shellsplit` 원본 3.0 µs, 포트 12.1 µs → 5.4 µs(브리지 개선 후). 판정은 같다.

## 브리지 비용

포트를 부를 때마다 인자와 결과를 JSON으로 주고받는다. 2026-11-23에 이 경로를 측정하고
줄였다(결정 B1–B4). 같은 컨테이너, 같은 기록 케이스, `bench --min-ms 300`의 작은 값:

| 유닛 | 함수 | 원본 | 포트 전 | 포트 후 | 개선 |
|---|---|---:|---:|---:|---:|
| colorsys (Python) | `rgb_to_hsv` | 477 ns | 21.3 µs | 7.6 µs | 2.8× |
| colorsys (Python) | `yiq_to_rgb` | 323 ns | 13.7 µs | 7.1 µs | 1.9× |
| jskit (JS, wasm) | `safeDiv` | 97 ns | 4.1 µs | 1.4 µs | 2.8× |
| jskit (JS, wasm) | `words` | 109 ns | 3.5 µs | 1.5 µs | 2.4× |
| shellwords (Ruby) | `shellescape` | 3.6 µs | 13.0 µs | 5.4 µs | 2.4× |
| shellwords (Ruby) | `shellsplit` | 3.0 µs | 12.1 µs | 5.4 µs | 2.2× |

단일 호출(`rgb_to_hsv(0.2, 0.4, 0.4)`을 5만 번)로 재면 Python 래퍼는 20.6 µs → 6.3 µs,
Go 래퍼(`DivMod`)는 3.8 µs → 3.0 µs다. 남은 Python 비용은 인코딩 약 1.7 µs, ctypes 호출 약
1.4 µs, Zig 쪽 처리 약 0.7 µs, `json.loads` 약 1.7 µs, 디코드 약 0.5 µs다. 이보다 줄이려면
JSON 대신 이진 형식이나 언어별 네이티브 확장이 필요하다.

이 컨테이너는 Python이 일반 개발 머신보다 느리게 돈다. 절대값보다 비율을 본다.

## 계산이 큰 함수의 CPU 모델 비교

2026-11-24, 같은 컨테이너(x86_64 Emerald Rapids, AVX-512), `tune --repeat 3 --min-ms 300`.
유닛은 Python `mandel(n, iters)`(복소수 반복)과 `isqrt_sum(n)`(정수 반복)이다. 호출 하나가 수백
µs를 일하므로 브리지 비용(수 µs)이 묻힌다. 모든 빌드가 기록 28/28과 일치했다.

| 최적화 | CPU | 호출당(기하평균) | 원본 대비 |
|---|---|---:|---:|
| ReleaseFast | `x86_64_v3` | 260 µs | 56.1× |
| ReleaseFast | `x86_64_v4` | 262 µs | 55.9× |
| ReleaseFast | `x86_64_v2` | 271 µs | 54.0× |
| ReleaseFast | `baseline` | 279 µs | 52.3× |
| ReleaseFast | `native` | 279 µs | 52.9× |
| ReleaseSafe | `baseline` | 283 µs | 54.5× |
| ReleaseSafe | `x86_64_v3` | 300 µs | 49.1× |

결론: 일이 큰 함수에서 포트는 원본보다 50배 넘게 빠르다. CPU 모델 차이는 3~7%로 작다. Zig는
부동소수 연산을 엄격한 순서로 하므로(곱셈·덧셈을 합치거나 순서를 바꾸지 않는다) 결과가 원본과
같고, 그 대신 벡터화할 여지가 적다. 배포는 `baseline`(기본)으로 충분하다. 몇 퍼센트가
중요하면 `x86_64_v3`로 빌드한다(2013년 Haswell 이후 CPU). Apple Silicon은 아직 실기에서 재지 않았다.

## 브리지 결과 해석 (Python)

호출 결과가 평범한 수, 이스케이프 없는 문자열, 참/거짓/null, 수만 있는 튜플이면 Python 래퍼가
`json.loads`를 건너뛴다. 같은 컨테이너에서 호출당:

| 함수 | 전 | 후 |
|---|---:|---:|
| `rgb_to_hsv` (튜플) | 4.7 µs | 3.6 µs |
| `clamp` (정수) | 3.1 µs | 2.4 µs |
| `slug` (문자열) | 3.4 µs | 2.2 µs |
| `split_words` (리스트) | 3.8 µs | 그대로(JSON 경로) |

Ruby에도 같은 지름길을 시험했지만 차이가 없었다(Ruby의 `JSON.parse`는 이미 C로 빠르다).
그래서 넣지 않았다.

## 배치 (`--batch`)

2026-11-23, 같은 컨테이너(4코어), ReleaseFast. 결과는 원본 반복문과 모두 같았다.

| 작업 | 원본 반복문 | 포트, 항목마다 호출 | 배치 1스레드 | 배치 4코어 |
|---|---:|---:|---:|---:|
| Python `slug`, 문자열 20,000개 | 34.9 ms | 95.1 ms (0.37×) | 17.4 ms (2.0×) | 6.7 ms (**5.2×**) |
| Ruby `shellescape`, 문자열 50,000개 | 127.1 ms | 259.8 ms (0.49×) | 150.1 ms (0.85×) | 23.8 ms (**5.3×**) |
| JS `words`, 문자열 20,000개 (wasm) | 8.8 ms | 38.1 ms (0.23×) | 26.6 ms (0.33×) | - |

배치 1스레드 값에는 항목을 Zig로 넘기는 시간이 들어 있다. 4코어 값은 한 번 만든 배치를 다시
부른 값이다. JS는 V8 JIT가 이런 작은 함수를 이미 빠르게 돌리고 wasm은 한 스레드라서, 배치도
원본보다 느리다. 결과를 JSON으로 돌려받는 비용이 남는다.

## 빌드 설정과 메모리 (`tune`)

2026-11-23, 같은 컨테이너(x86_64 Emerald Rapids), `tune --min-ms 50`. 모든 조합이 기록과
일치했다(colorsys 1182/1182, jskit 866/866, textkit 100/100).

| 유닛 | 관찰 |
|---|---|
| textkit (Python) | 18개 조합의 호출당 시간이 5.9~10.7 µs. 같은 설정을 다시 재도 이만큼 흔들린다. 브리지가 지배한다. |
| jskit (JS, wasm) | ReleaseFast 2.7 µs, ReleaseSmall 3.3 µs, ReleaseSafe 4.4 µs. wasm 크기 999 KiB → 79 KiB(Small). |
| colorsys (Python) | 네이티브 피크 1124 B, 호출당 할당 0.02(arena 재사용). `page` 할당자는 1418 B, 할당 0.04로 더 나쁘다. |
| 라이브러리 크기 | ReleaseSafe 약 3.8 MiB, ReleaseFast 약 1.5 MiB, ReleaseSmall 약 95 KiB. |

결론: 작은 함수에서는 CPU 모델과 할당자의 차이가 잡음보다 작다. 그래서 `tune`은 잡음 안의
동점을 baseline·ReleaseSafe·smp 쪽으로 정한다. 크기가 중요하면 `--goal size`(ReleaseSmall)가
분명히 이긴다. 속도 차이를 보려면 한 호출이 수 µs 이상 일하는 단위로 포트한다.

## 픽스처에서 잡힌 실제 차이

* `tcli`(app 모드): `--traps`가 만든 빈 파일 이름·아주 긴 파일 이름에서 Python 원본이
  traceback으로 죽었다. 원본에 쓰기 오류 처리를 넣고 포트도 같게 했다.
* `textkit`(Python): Python 3.12+의 `sum()`은 float를 Neumaier 보정 합으로 더한다.
  단순 합으로 바꾼 돌연변이는 `mean`에서만 잡힌다.
* `jskit`(TS): `Math.trunc(-0.5)`는 `-0`, `s.length`는 UTF-16 단위, JS `\s`는 U+FEFF를
  포함한다.
* `gokit`(Go): `strings.Fields`의 공백 집합, `MinInt64 / -1`은 패닉 없이 감싼다,
  0으로 나누면 `runtime error: integer divide by zero` 패닉.
* `TextOps`(Java): `Math.floorMod`, int 덧셈 오버플로, UTF-16 회문, `String.trim()`은
  U+0020 이하 문자를 모두 지운다.
