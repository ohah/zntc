# Test Suite

## Test262 (TC39 정합성)
```bash
zig build test262                        # 러너 자체 유닛 테스트
zig build test262-run                    # 전체 실행 (50,504건, pass-rate 측정)
zig build test262-run -- --filter=language  # 언어 기능만
zig build test262-run -- --verbose       # 상세 출력
```
- 결과 (2026-04-29 기준): **50,504 / 50,504 통과 (0 fail, 100%)**
- 러너 위치: `src/test262/`, 입력 서브모듈: `tests/test262/`
- excludelist: 엔진 의존 / 스펙 외 항목만 (현재 0건)

`CI`의 Ubuntu Debug job은 유닛 테스트용으로 만든 CLI를 재사용해
`language/` 전체를 실행한다. 러너 자체 유닛 테스트도 `lib-unit-test`에
포함되므로 별도 Test262 빌드나 job을 두지 않는다. 소스뿐 아니라 빌드 설정, workflow,
Test262 서브모듈 pin 변경도 정합성 검증을 실행한다.

## 유닛 테스트 (Zig)
```bash
zig build test                           # 모든 모듈 유닛 + 통합 Zig 테스트
```
주요 테스트 파일은 `*_test.zig` 로 분리되어 모듈별 디렉토리에 함께 위치.

### 테스트 코드 배치 규약

표준은 **옆 파일 분리**다 — `foo.zig` 의 테스트는 `foo_test.zig` 로 빼고,
같은 디렉토리 `mod.zig` 의 `test {}` 블록에서 `_ = @import("foo_test.zig");`
로 aggregate 한다. lexer/parser/semantic/regexp 가 이 형태로 정착돼 있다.

> Zig 의 `test {}` 블록과 거기서 import 되는 `*_test.zig` 는 `zig test`
> 빌드일 때만 컴파일된다. 일반 `zig build`(exe/lib/napi/wasm)에는 테스트
> 코드가 **단 1바이트도 들어가지 않는다.** 즉 "테스트가 실행 바이너리에
> 섞인다" 는 우려는 사실이 아니며, 분리는 순수히 가독성/일관성 목적이다.

**인라인 `test {}` 허용 예외 — private(비-`pub`) decl 의존.** 옆 파일
`foo_test.zig` 는 `@import("foo.zig")` 의 `pub` decl 만 볼 수 있다. 비-`pub`
함수를 직접 검증해야 하면 옆 파일로 못 빼므로 `foo.zig` 안 인라인 `test {}`
를 유지하되, 그 사유를 한 줄 주석으로 남긴다 (단지 `pub` 노출만을 위해
API 를 오염시키지 말 것).

신규 테스트는 위 표준을 따른다. **이관은 cli/app 완료(#3498)로 종료** —
전수 감사 결과 잔여 인라인 ~2466 test 는 file-private decl 을 화이트박스로
직접 검증하는 것이라 옆 파일 이관 시 `pub` 노출이 필요하고, 이 레포는
테스트 목적의 pub 노출을 한 적이 없다(기존 분리 `*_test.zig` 는 전부
`ScopeId`/`Bundler` 같은 *원래 공개* API 의 블랙박스 테스트였다).
캡슐화 유지가 이 레포의 확정 방침이므로 **잔여 인라인을 pub 노출로 분리
재시도하지 말 것** — 이는 표면 정리가 아니라 캡슐화 약화다.

| 영역 | 위치 | 비고 |
|------|------|------|
| 렉서 | `src/lexer/{scanner,token,unicode}_test.zig` | 토큰/유니코드 ID/JSX |
| 파서 | `src/parser/{parser,ast,ast_walk}_test.zig` | AST 24B layout, walker identity |
| 의미 분석 | `src/semantic/{analyzer,checker,scope,symbol}_test.zig` | Reference flags, hoisting |
| 트랜스포머 | `src/transformer/{transformer,minify,worklet*}_test.zig` | 다운레벨/미니파이 |
| 코드젠 | `src/codegen/codegen_test/*.zig` + `mangler_test.zig`, `sourcemap_test.zig` | E2E 출력 어서션 |
| 번들러 | `src/bundler/tests/scenarios/*.zig` + 모듈별 `*_test.zig` | 통합 + unit |
| 정규식 | `src/regexp/{parser,ast,flags,unicode_property}_test.zig` | regex AST/플래그 |
| 서버 | `src/server/{dev_server,file_watcher,mime}_test.zig` | HTTP/HMR/MIME |
| 변환 fixture | `src/test_fixtures.zig` + `src/fixtures/transform/` | 입력 파일과 기대 출력 파일 비교 |
| 회귀 | `src/test_regression.zig` | 예전에 고친 파서·코드젠 버그. 진단 문구와 출력 전체를 비교 |
| DTO sync | `src/config_options_dto_test.zig` | Zig DTO ↔ TS BuildOptions 필드 검증 |

### 데이터 경쟁 찾기

모듈은 여러 스레드가 함께 파싱하고 출력한다. 스레드가 같이 읽는 그래프나 링커를 고쳤으면 스레드 검사기(ThreadSanitizer)로 확인한다. 기본 테스트에는
들어 있지 않다.

```bash
node scripts/thread-sanitizer.mjs --filter "<이름>"    # 이름에 이 글자가 들어 있는 테스트
node scripts/thread-sanitizer.mjs                      # 이름에 "workers that"이 들어 있는 테스트 모두. 하나에 몇 분씩 걸린다
```

같은 경쟁은 한 번만 보여 주고, 하나라도 있으면 종료 코드가 1이다. 구조체나 배열을 통째로 복사하는 쓰기도 보지만, 40바이트가 넘는
구조체에 값을 한 번에 채우는 쓰기는 보지 못할 수 있다. 테스트용 할당기는 잠금 때문에 경쟁을 가리므로, 이 검사에 쓸 테스트는
`builtin.sanitize_thread`일 때 `std.heap.c_allocator`를 쓴다.

## 통합 테스트 (Bun)
```bash
cd tests/integration && bun test         # CLI/NAPI 통합 테스트
cd tests/e2e && bun test                 # Playwright E2E (dev server, 브라우저)
```

`CI`의 전체 통합 스위트는 Ubuntu에서 실행한다.
`determinism.test.ts`의 N=10 반복, `compat-table.test.ts`, `swc-compare.test.ts`,
`hermes-runtime.test.ts`도 이 실행에 포함되며 별도 job으로 중복 실행하지 않는다.
compat-table 데이터는 실행 전에 추출하고 보고서는 artifact로 보관한다.
Hermes runtime과 RN fixture를 미리 설치하고 작은 입력으로 Linux Hermes 실행과
bytecode 컴파일을 확인한다. 실제 RN 번들 검증은 통합 스위트에서 실행하므로,
테스트 탐색 순서나 누락된 의존성 때문에 검증이 생략되지 않는다.

macOS는 네이티브 파일 감시(kqueue), HTTP/TLS, NAPI lifecycle 및 watch/HMR 경로를
아래 12개 파일로 검증한다. 그 밖의 전체 통합 스위트는 Ubuntu가 담당하며,
플랫폼별 NAPI/패키지 ABI 검증은 `CI` workflow에 유지한다.

- 파일 감시와 HMR: `watch-json.test.ts`, `watch-stress.test.ts`, `hmr.test.ts`
- dev server: `devserver.test.ts`, `devserver-sse.test.ts`, `dev-server-tls.test.ts`, `js-dev-server-lazy.test.ts`
- NAPI: `napi-dev-server.test.ts`, `napi-dev-server-quiet-regression.test.ts`, `napi-lazy-primitives.test.ts`, `napi-tls-self-check.test.ts`
- 파일 경로·캐시: `tsconfig-cache.test.ts`

watcher를 시작하지 않는 `napi-dev-jsx-binding.test.ts`, `napi-lazy-dev-hmr.test.ts`는
일반 실행에서는 Ubuntu가 검사하고, macOS에서는 확장 실행 때 추가한다.

### 실 라이브러리 fixture
- 루트 `bun install` 로 `clsx`/`nanoid`/`zod`/`react`/`react-dom`/`preact`/`immer`/`date-fns`/`rxjs`/`lodash-es` 등 자동 설치 → `manual-chunks-smoke` / `inline-dynamic-imports-smoke` 의 `test.skipIf(!hasPackage(...))` 통과.
- **emotion v10** 은 v11 과 동일 트리에 공존 불가 → 별도 격리 install 필요:
  ```bash
  cd tests/integration/fixtures/emotion-v10 && bun install
  ```
  미설치 시 `emotion-v10.test.ts` 의 `describe.skipIf(!hasV10)` 로 전체 skip.

`tests/integration/tests/` 주요 스위트 (총 60+):

**번들러 / 코드젠**
- `bundle-smoke.test.ts` — 번들 스모크 (다중 케이스)
- `bundle-circular-cycle.test.ts` / `bundle-dynamic-import.test.ts` — 순환 / dynamic import
- `tree-shake-precision.test.ts` / `const-value-inline.test.ts` / `export-preserve-minify.test.ts`
- `inline-dynamic-imports{,-smoke}.test.ts` / `manual-chunks{,-smoke}.test.ts` / `preserve-modules.test.ts`
- `runtime-helpers.test.ts` / `runtime-helper-virtual-module.test.ts`
- `mangler-minify.test.ts` / `minify-orphan-dead-store.test.ts`

**소스맵**
- `sourcemap.test.ts` / `sourcemap-footer.test.ts` / `round4-sourcemap.test.ts`

**ES 타겟 / Hermes / RN**
- `downlevel.test.ts` / `downlevel-edge.test.ts`
- `compat-table.test.ts` (kangax ES5~ES2022, 237 subtests) + `compat-table-extract.cjs`
- `swc-compare.test.ts` (29 cases × 9 targets)
- `es5-rn.test.ts` / `es5-call-super.test.ts` / `es5-class-super-shared-node.test.ts` / `es5-stage3-decorator.test.ts`
- `rn-version-hermesc.test.ts` — `--rn-version` 출력을 그 버전의 `hermesc`로 컴파일한다. `examples/`에 설치된 버전을 쓰고, `ZNTC_HERMESC_DIR=<폴더>`로 `<폴더>/0.79/hermesc`처럼 더 줄 수 있다. 컴파일러가 없으면 그 부분만 건너뛴다.
- `hermes-runtime.test.ts` / `polyfill-rbm.test.ts` / `rn-refresh-prelude.test.ts` / `node-compat.test.ts`

**Flow / RSC / 데코레이터**
- `flow-rn.test.ts` / `flow-component-react-ref.test.ts`
- `rsc-directives.test.ts`
- `stage3-decorator{,-smoke}.test.ts`

**dev 서버 / HMR / watch**
- `devserver.test.ts` / `hmr.test.ts`
- `watch-json.test.ts` / `watch-stress.test.ts`

**Resolve / 외부 호환**
- `resolve-fallback.test.ts` / `browser-field.test.ts` / `block-list.test.ts`
- `vite-plugin.test.ts` / `zntc-config-bundler.test.ts`

**ESM / namespace / semantic 회귀**
- `esm-enum-hoisting.test.ts` / `esm-function-hoist.test.ts`
- `ns-shadow-runtime.test.ts` / `ns-var-collision.test.ts`
- `semantic-{arrow-var-hoist,block-function-hoist,lexical-hoist}.test.ts`

**Profile / 진단 / asset**
- `profile-flags.test.ts` / `profile-parity.test.ts` / `bench.test.ts`
- `ast-info-preservation.test.ts` / `asset-registry.test.ts`
- `strict-execution-order.test.ts` / `stop-after.test.ts` / `batch-e-cli.test.ts`

**광역 fuzz 회귀** (Zig 유닛에 영구 보존)
- `round1-fuzz.test.ts` / `round2-fuzz.test.ts` — 라운드 1/2 회귀

**TypeScript 컴파일러 케이스 (36개)**
- `tests/integration/tests/tsc/` — `classes`, `enums`, `decorator`, `es2021`~`es2025`, `es6-*`, `generators`, `expressions`, `ts-import-equals`, `ast-layout-snapshots` 등

**CSS**
- `css-bundle.test.ts` (@import 체인, 순환, 중복 제거, BOM, 대용량)
- `css-library-smoke.test.ts` (Emotion, Styled-Components, 네이티브 CSS)

`tests/e2e/tests/` (Playwright):
- `smoke.test.ts` / `browser-smoke.test.ts` — 브라우저 번들 실행
- `sourcemap-e2e.test.ts` — 브라우저 stack trace 매핑
- `vite-app-e2e.test.ts` / `zntc-app-builder-e2e.test.ts` — Vite/zntc.app 빌더

## 스모크 테스트 (실제 패키지 빌드)
```bash
cd tests/benchmark && bun run smoke.ts          # 144 케이스 빌드+실행 검증 (vs esbuild/rolldown/rspack)
bun run smoke.ts -- --filter=react              # 특정 패키지만
bun run smoke.ts -- --keep-output               # 산출물 보존 (디버깅)
```
- esbuild 출력을 baseline 으로 ZNTC / rolldown / rspack 출력 일치 검증
- 빌드 성공 + 실행 성공 + 출력 일치 3단 어서션
- `smoke-diagnostics.test.ts` — 결과를 통합 테스트에서 다시 회귀 어서션

## 실제 패키지 비교

실제 npm 패키지와 그 하위 경로 229개를 번들하고 실행해서, 번들하지 않고 Node에서 불러온 결과와 이전 버전의 결과와 비교한다. 기본 테스트와 CI에는
들어 있지 않으니 **릴리스 전에 직접 실행한다.**

```bash
# release 빌드가 빠르다. zntc.node 와 dist 를 먼저 만든다
zig build napi -Doptimize=ReleaseFast && cp zig-out/lib/zntc.node packages/core/ && bun run --cwd packages/core build:js
bun install --frozen-lockfile --ignore-scripts --cwd scripts/compare-packages   # 비교할 패키지 (약 1.5GB)

node scripts/compare-packages.mjs                                        # 마지막으로 배포된 버전과 비교
node scripts/compare-packages.mjs --only react,axios --modes browser+esm # 몇 개만
node scripts/compare-packages.mjs --only d3 --keep /tmp/out              # 출력 파일을 남겨 들여다보기
node scripts/compare-packages.mjs --max-growth 5%                        # 크기가 5%까지 커지는 것은 넘어가기
```

- `scripts/compare-packages.json`의 패키지를 `import`, `import()`, `require()`로 불러오는 파일을 만들고 browser/node × esm/cjs/iife로
  번들한다. `splitting`, `minify`, es5도 포함하고, 일부는 es2017과 es2020으로도 만든다. 그리고 패키지마다 export 를 하나만 import 하는 파일도 만든다(`named`: 첫째 · 가운데 · 마지막 · default 와
  json 의 `named`에 있는 잘 알려진 이름). 나머지를 버릴 때 필요한 것까지 버리는지, 버려야 할 것이 남아 커지는지는 여기서 드러난다. 모두
  버전마다 약 20,000번이고, `--kinds named`처럼 골라서 할 수 있다. 컴파일러가 죽으면 그 빌드를 실패로 적고 계속한다.
- 패키지가 내보내는 이름과 값의 종류를 비교한다. 값이 맞는지, 함수가 잘 도는지는 보지 않는다. 출력은 `node_modules`가 보이지 않는
  폴더에서 실행하므로, 번들에 들어가지 않은 패키지가 있으면 실패한다.
- 출력이 쓰는데 어디에도 선언되지 않은 이름도 찾는다(`uses …, which nothing declares`). 선언이나 import 를 잘못 버리면 생기고, 시작할 때 부르지
  않는 함수 안에 있어도 드러난다. `typeof`로 확인하는 이름과 전역 이름은 뺀다.
- `--bundlers <폴더>`를 주면 그 폴더의 `node_modules`에 있는 esbuild · Rolldown · Rspack · Bun 으로도 같은 것을 만들어 같은 기준으로 표를
  낸다. 폴더는 아래 "웹 번들러 비교"의 `install`로 만든 것을 써도 된다. 표는 맞음 · 분명한 메시지로 거절 · 불가능(모두 틀리면 패키지의
  사정으로 본다) · 틀림을 따로 센다. 함수 이름이 바뀐 것과 부르지 않는 함수에서 없어진 이름은 표에서 틀림으로 세지 않는다.
  종료 코드에는 영향이 없다. 모두 맞은 것의 크기(원본과 gzip)와 ZNTC 가 가장 큰 차이로 지는 패키지도 적는다.
- Node가 불러오지 못하는 것은 비교하지 않고 이유와 함께 따로 적는다. 이유가 json의 `skipped`에 없으면 `FAIL`이다. 마지막에 실제로
  비교한 패키지와 빌드 수를 적는다.
- 방식마다 한 줄을 쓴다. `FAIL`은 이전 버전에서 되던 것이 지금 안 된다는 뜻이고 종료 코드가 1이다. 두 버전에서 모두 틀린 것까지 보려면
  `--details`를 붙인다. `--json <파일>`로 결과를 저장하면 `--from <파일>`로 다시 볼 수 있다.
- 두 버전에서 모두 맞는 것은 크기도 비교한다. 불러오는 방법과 출력 방식마다 합계를 내고, `--max-growth`(기본 2%)보다 커지면 `FAIL`이다.
  가장 많이 커진 패키지 10개를 함께 보여 준다. 커지는 것이 맞는 경우는 json의 `growth`에 이유와 함께 적는다.
- 이전 버전은 `node_modules/.bun`에 설치된 `@zntc/core-<platform>` 중 가장 새 것이다. 다른 것은 `--against <@zntc/core 폴더>`와
  `--against-addon <파일>`로, 지금 버전은 `--core`와 `--addon`으로 고른다.
- 실패가 당연한 것은 json의 `expected`에 이유와 함께 적는다 (예: IIFE는 Node 모듈을 import할 수 없다). 고쳐져서 더 이상 실패하지 않으면
  지우라고 알리고 종료 코드가 1이다.
- 패키지 버전은 `scripts/compare-packages/package.json`과 `bun.lock`에 고정돼 있다. 설치된 버전이 다르면 시작하지 않는다. 새 패키지는
  그 폴더에서 `bun add --exact <이름>`으로 넣고 json의 `packages`에 이름을 적는다. 아직 많이 쓰거나 고장을 찾아 준 옛 버전은
  `"lru-cache-5": "npm:lru-cache@5.1.1"`처럼 다른 이름으로 함께 둔다.
- 무엇을 만들고 어떻게 실행하고 무엇을 맞다고 보는지는 `scripts/compare-packages/check.mjs`에 있다. 다른 번들러를 잴 때도 이 파일을 쓴다.

### 패키지의 동작 비교

위의 비교는 이름과 값의 종류만 본다. 메시지가 빈 문자열이 되거나 로케일이 등록되지 않아도 이름은 그대로라서 드러나지 않는다. `--behaviour`는
패키지를 실제로 쓰는 짧은 프로그램을 번들하고, 출력이 찍은 글자를 번들하지 않은 프로그램이 Node에서 찍은 것과 비교한다. **릴리스 전과 트리 셰이킹, CommonJS,
해석 규칙을 바꾼 뒤에 직접 실행한다.**

```bash
node scripts/compare-packages.mjs --behaviour                                 # 전부, 마지막으로 배포된 버전과 비교
node scripts/compare-packages.mjs --behaviour --only moment,zod --details     # 이름에 이 글자가 있는 프로그램만
node scripts/compare-packages.mjs --behaviour --bundlers <폴더>               # 다른 번들러도 같은 프로그램으로
```

- 프로그램은 `scripts/compare-packages/programs.md`에 있다. 제목이 이름이고 코드 블록이 프로그램이다. 새로 넣을 때 지킬 것도 그 파일 앞에 있다.
- 패키지는 이 저장소에 이미 설치된 것(`node_modules/.bun`, 버전은 `bun.lock`)을 쓰므로 따로 설치하지 않는다. 다른 폴더는 `--packages`로 고른다.
- 프로그램마다 browser의 esm · esm+minify · cjs+minify · iife+minify+es5, node의 esm · cjs, React Native로 만들고, `splitting`에서는 프로그램을
  `import()` 뒤에 둔다. 출력은 `node_modules`가 보이지 않는 폴더에서 실행한다. Node에서만 도는 프로그램은 iife로 만들지 않는다.
- 두 버전에 3~5분, 다른 번들러 넷까지 10분쯤 걸린다.
- `react-dom`은 버전이 다른 `react`를 거부하는데, 이 저장소에는 React Native가 고른 `react`를 보는 라이브러리가 있다. 그런 라이브러리는 작업 폴더에
  복사해서 프로그램과 같은 React를 보게 한다.
- `iife`는 `require`가 없는 곳에서 실행한다. Node로 바로 실행하면 `require`가 있어서, 브라우저에서만 틀리는 것이 맞아 보인다.
- 문서가 필요한 프로그램에는 jsdom을 준다. 번들에는 들어가지 않는다.
- React Native에서만 틀리면 Metro로도 만들어 본다. Metro도 같으면 `behaviour.expected`에 적을 것이지 고칠 것이 아니다.
- `FAIL`은 이전 버전에서 되던 것이 지금 안 되거나, 프로그램이 Node에서 실행되지 않는다는 뜻이고 종료 코드가 1이다. 두 버전에서 모두 틀린 것은
  `--details`로 본다. 실패가 당연한 것은 `compare-packages.json`의 `behaviour.expected`에 이유와 함께 적는다.

#### React Native에서 패키지의 초기화 순서와 진입점 확인

`node scripts/compare-packages.mjs --behaviour --only arktype,preact,echarts,firebase`로 확인한다. 기본 설정에서는 Metro와 같은 오류가
나는지 패키지별로 검사한다. 이어서 `verify`에 적은 설정으로 해당 프로그램을 다시 번들한다. `configured React Native`는 현재 버전의
출력이 Node와 같아야 통과하며, 다른 번들러와 비교하는 표에는 포함하지 않는다. 이 검사는 Node에서 번들을 실행한다.

다음은 2026-12-27에 확인한 `@zntc/core`의 `buildSync()` 옵션 예시다. 앱에 필요한 항목만 적용한다.

- Preact 10.29.1은 첫 렌더링 전에 훅을 등록해야 한다. 앱의 `before.mjs`에 `import 'preact/hooks';`를 적고 그 파일의 절대 경로를
  `runBeforeMain`에 추가한다. `require.resolve('preact/hooks')`는 앱이 쓰는 ES 모듈과 다른 파일을 가리킬 수 있다.
- ArkType 2.2.0과 `@ark/schema` 0.56.0은 첫 스코프를 만들기 전에 스키마 기본값을 등록해야 한다. 아래의 `kinds`를
  `runBeforeMain`에 추가한다. 내부 경로이므로 패키지를 업데이트한 뒤에는 다시 확인한다.
- ECharts 6.0.0과 tslib 2.3.0은 `conditions: ['module']`을 주면 tslib가 ES 모듈 진입점을 쓴다. 이 조건은 다른 패키지의
  진입점에도 영향을 준다.
- Firebase 11.3.1은 앱과 Auth가 같은 `@firebase/app` 인스턴스에 등록하고 조회하도록 아래의 `alias`를 지정한다.

앱 루트의 ES 모듈에서 다음과 같이 경로를 구할 수 있다. React Native 프리셋이 지정한 `runBeforeMain` 목록은 유지한다.

```js
import { createRequire } from 'node:module';
const app = createRequire(import.meta.url);
const kinds = createRequire(app.resolve('arktype')).resolve('@ark/schema/internal/kinds.js');
const alias = { '@firebase/app': createRequire(app.resolve('firebase/app')).resolve('@firebase/app') };
```

## 파일 하나씩 변환

실제 패키지의 ES 모듈 파일을 하나도 빠짐없이 따로따로 CommonJS로 바꾸고(Jest 같은 도구가 하는 일이다), `require()`로 불러와서 Node에서 원래 패키지를
불러온 결과와 비교한다. 위의 비교는 번들만 보므로 `transpile()`과 `zntc file.js`의 잘못은 여기서 드러난다. **릴리스 전과 변환기나 코드 생성기를
크게 바꾼 뒤에 직접 실행한다.**

```bash
bun install --frozen-lockfile --ignore-scripts --cwd scripts/compare-packages   # 위의 비교와 같은 패키지
node scripts/check-single-files.mjs                                             # 전부
node scripts/check-single-files.mjs --only date-fns,d3 --forms es2017           # 몇 개만
```

- `package.json`에 `"type": "module"`이 있는 패키지를 그대로, minify, es5, es2017로 바꾼다(`--forms`).
- 패키지가 내보내는 이름과 값의 종류를 비교한다. 다르거나, 불러올 수 없거나, 바꾸지 못한 파일이 하나라도 있으면 `FAIL`과 이유를 적고 종료 코드가 1이다.
- 패키지마다 프로세스를 따로 쓰므로 컴파일러가 죽어도 나머지를 계속한다(`--jobs`, 기본 3개). 다른 애드온은 `--addon`, 다른 `@zntc/core`는 `--core`로 고른다.
- 비교할 수 없는 패키지는 스크립트의 `SKIPPED`에 이유와 함께 있다.

## 저장을 되풀이하는 비교

`watch()`로 다시 만든 결과가 처음부터 새로 만든 결과와 같은지 본다. 작은 프로젝트를 무작위로 만들고, 값과 export와 import와 파일을 바꾸고 지우고,
`package.json`과 `tsconfig.json`도 고치면서 저장할 때마다 두 결과를 비교한다. 글자가 다르면 둘을 실행해서 출력까지 비교한다. 기본 테스트에는
들어 있지 않으니 릴리스 전에 직접 실행한다.

```bash
node scripts/compare-rebuilds.mjs                       # 아홉 가지 방식, 방식마다 프로젝트 6개를 14번씩 저장
node scripts/compare-rebuilds.mjs --modes dev --seed 7 --projects 1 --keep /tmp/out   # 하나만 다시 만들어 들여다보기
node scripts/compare-rebuilds.mjs --against <이전 버전의 @zntc/core 폴더>             # 이전 버전은 맞고 지금은 틀린 것만 세기
```

`--seed`가 같으면 프로젝트와 고치는 순서가 늘 같다. 방식마다 한 줄을 쓰고, 새로 틀린 것이 있으면 종료 코드가 1이다.
이미 알고 있는 실패는 이유와 함께 `scripts/compare-rebuilds.json`에 적어 둔다. 적어 둔 것이 이제 맞아도 종료 코드가 1이니 그때 지운다. 새로 만드는 것부터 실패하는
프로젝트는 비교할 것이 없어서 세지 않는다. 먼저 `packages/core`를 빌드해야 하고, 다른 애드온은 `--addon`과 `--against-addon`으로 고른다.

## iOS 시뮬레이터 스모크

React Native 앱이 실제 기기 환경에서 도는지 확인한다. 기본 테스트와 CI에는 들어 있지 않고, macOS와 Xcode가 있을 때 직접 실행한다.

1. `examples/react-native-bare` 같은 앱을 Debug로, 출시용도 보려면 Release로 빌드한다. 앱 폴더에 필요한 패키지와 pod가 설치돼 있어야 한다.
2. 시뮬레이터를 하나 만들고 udid를 확인한다. `xcrun simctl create zntc-smoke "iPhone 17 Pro"`
3. 스크립트를 실행한다.

```bash
node scripts/rn-ios-smoke/run.mts --project <앱 폴더> --device <udid> \
  --debug <Debug .app> --release <Release .app> --metro --shots <결과 폴더>
```

스크립트는 앱 폴더에 `smoke/`를 만들어 화면을 바꿔 넣고, 끝나면 지운다. 개발 서버에서 첫 화면, Fast Refresh, 문법 오류 화면,
새 파일과 import, `import()`, 이미지와 JSON, 콘솔 전달, 오류 위치, 다시 읽기, 서버 재연결을 차례로 확인한다. `--release`가 있으면 서버 없이
시작하는지 보고 첫 화면까지의 시간을 재며, `--metro`가 있으면 Metro로 만든 번들과 번갈아 비교한다(`--runs`, 기본 5번).

결과 폴더의 `report.md`에 항목별 통과 여부가, 그 옆에 화면 사진이 남는다. 시뮬레이터가 150초 안에 부팅되지 않으면 그 사실만 적고 멈춘다.

컴퓨터가 바쁠 때 동작만 확인하려면 `--patience 4`로 모든 제한 시간을 네 배로 늘린다. 이때 나온 시간은 비교에 쓸 수 없다. 도중에 중단해도 개발 서버와
시뮬레이터를 끄고 `smoke/`를 지운다.

## 기기 없이 React Native 앱 켜 보기

React Native 앱을 개발용, 릴리스용, 압축한 릴리스용으로 번들하고, 세 번들을 첫 화면까지 실행한다. 네이티브 쪽은 `scripts/rn-start/host.js`가 흉내 낸다.
앱이 아예 켜지지 않는 고장을 몇 초 만에 찾는다. 기본 테스트에는 들어 있지 않으니 릴리스 전에 직접 실행하고, 화면과 네이티브 동작은 위의 iOS
시뮬레이터 스모크로 본다.

```bash
node scripts/rn-start.mjs --app examples/react-native-bare              # Node.js 의 엔진으로 실행
node scripts/rn-start.mjs --app <앱 폴더> --hermes <Hermes 실행 파일>   # Hermes 로 실행
```

`--app`은 여러 번 쓸 수 있다. 번들마다 한 줄을 쓰고, 하나라도 첫 화면을 그리지 못하면 종료 코드가 1이다. `--hermes`에는 넘겨받은 파일을 차례로 실행하고 `print`와
`setTimeout`이 있는 프로그램을 준다. 앱에 의존성이 설치되어 있어야 하고, 먼저 `packages/core`와 `packages/react-native`를 빌드해야 한다.
다른 패키지 폴더와 애드온은 `--packages`와 `--addon`으로 고른다.

## 번들 perf 도구 비교
```bash
# ZNTC / Rolldown / Rspack 을 같은 fixture 로 실측 비교
bun run tests/benchmark/bundle-perf.ts

# JSON 결과 덤프
bun run tests/benchmark/bundle-perf.ts --output ./bundle-perf.json
```
- fixture 3종 (small 10 / medium 100 / large 200 모듈, externals 포함)
- 워밍업 5회 + 측정 20회 → CLI wall time median 비교
- 체크인된 bundle-perf baseline 없음. 같은 CI runner 에서 ZNTC / Rolldown / Rspack 을 나란히 돌린 실측값만 보고한다
- ZNTC `--profile=all` total 은 내부 phase 진단용으로만 별도 기록한다
- CI: `benchmark.yml`은 `performance` 라벨 PR, 매일 17:35 UTC, 수동 실행에서 Ubuntu로 측정한다. 입력은 벤치마크가 직접 생성하므로 `vendor/mimalloc`·`vendor/boringssl`만 checkout하고 Test262 corpus는 받지 않는다. 회귀 보고서와 표는 실행 요약, JSON은 artifact로 남긴다.

## 첫 빌드 비교

첫 빌드의 시간과 최대 메모리를 배포된 버전과 비교한다. 기능 테스트는 느려진 빌드를 알아채지 못하므로, 릴리스 전과 파서·변환기·번들러의 큰 변경 뒤에 실행한다.

```bash
bun run --cwd packages/core build:local && bun run --cwd packages/react-native build   # 재려는 애드온과 dist
node scripts/check-first-build.mjs                                                   # npm의 최신 버전과 비교
node scripts/check-first-build.mjs --against 0.1.10 --app examples/react-native-large
```

- 재는 것: React 웹 앱 하나와 React Native 앱(`--app`, 기본은 의존성이 설치된 `examples/react-native-bare`)의 개발 빌드와 릴리스 빌드.
- `import()`로 여는 페이지가 25개, 100개인 앱도 `splitting`으로 만든다. 청크가 네 배일 때 배율이 크게 오르면 청크 수의 제곱에 비례하는 단계가 생긴 것이다.
- `transpile()`도 작은·중간·큰 파일 하나씩(17KB, 268KB, 1MB)으로 잰다. 파일이 클수록 배율이 커지면 파일 크기의 제곱에 비례하는 단계가 생긴 것이다.
- 빌드마다 새 프로세스를 쓰고 두 버전을 번갈아 돌린다. 첫 바퀴는 버리고 중앙값을 적는다(`--runs`, 기본 5번).
- 시간이나 메모리 중 하나라도 배포된 버전의 1.1배를 넘으면 `OVER`를 붙이고 종료 코드가 1이다(`--limit`).
- 배포된 버전은 임시 폴더에 npm으로 설치한다. 이미 설치한 폴더가 있으면 `--against <폴더>`, 다른 애드온은 `--addon`으로 고른다.
- 릴리스마다 조금씩 나빠지는 것은 최신 버전과만 비교하면 보이지 않는다. `--against`로 오래된 버전과도 비교한다.

## 디스크 캐시 비교

디스크 캐시를 켜면 파일을 두 가지 길로 읽는다. 캐시가 비어 있으면 파서로, 차 있으면 캐시에서 읽는다. 두 길의 결과는 캐시 없이 만든 번들과 같아야 한다. 다르면 첫 빌드에서 실행된 모듈이 다음 빌드에는 없을 수 있다.

```bash
node scripts/check-disk-cache.mjs                                     # 설치된 패키지와 React Native 예제
node scripts/check-disk-cache.mjs --app <React Native 앱> --addon <zntc.node>
```

- 재는 것: `tests/benchmark`에 설치된 패키지를 옵션 네 가지로, React Native 앱을 릴리스·압축한 릴리스·개발로 빌드한다. 저마다 캐시 없이, 빈 캐시로, 찬 캐시로 세 번 빌드해 비교한다.
- 다른 번들이 있으면 `OTHER`를 붙이고 종료 코드가 1이다.
- 커밋하지 않은 변경이 있는 채로 빌드한 프로그램은 디스크 캐시를 쓰지 않는다. 그래서 커밋한 상태로 빌드한 애드온으로 돌린다. 캐시에 아무것도 쓰이지 않으면 스크립트가 그렇게 말하고 멈춘다. 파서 뒤의 단계를 바꿨을 때 커밋 전의 프로그램으로만 비교하면 이런 결함은 보이지 않는다.
- 작은 경우는 통합 테스트 `disk-cache-same-output.test.ts`가 실행 결과까지 본다.

## 웹 번들러 비교

같은 프로젝트를 ZNTC, esbuild, Rolldown, Rspack, Bun, Vite, webpack, Rollup, Rsbuild, Parcel(2와 3 알파)로 빌드하고 결과를
실행해 본다. 기본 테스트에는 들어 있지 않다. 버전은 `scripts/bench-web/contenders.mjs` 한 곳에 정확히 적혀 있다.

```bash
# 1. 준비: 번들러와 프로젝트를 저장소 밖의 폴더에 내려받는다 (약 1.2 GB). ZNTC 는 이 저장소에서 빌드한 것을 복사한다.
zig build napi && bun run --cwd packages/core build:js && bun run --cwd packages/server build && bun run --cwd packages/web build
node scripts/bench-web.mjs install --dir <폴더>

# 2. 크기, 정확성, 메모리: 다른 작업이 돌고 있어도 된다.
node scripts/bench-web.mjs measure --dir <폴더> --out <결과 폴더> --parts size,memory

# 3. 시간: 조용한 기계에서. 나눠서 실행하면 같은 결과 폴더에 쌓인다.
node scripts/bench-web.mjs measure --dir <폴더> --out <결과 폴더> --parts build --projects app-10000
```

- 프로젝트: 공개 벤치마크 [rolldown/benchmarks](https://github.com/rolldown/benchmarks)의 `apps/1000`, `apps/10000`(19,014모듈),
  `apps/react-dashboard`(라이브러리 37개)를 커밋을 고정해 소스 그대로 쓴다. 여기에 `scripts/bench-web/apps`의 작은 앱(CSS, 이미지,
  JSON, 지연 라우트, 워커)과 진입점 4개짜리 라이브러리가 더해진다.
- 재는 것(`--parts`): `size`(JS·CSS의 raw/gzip/Brotli, 파일 수, 동작 여부), `memory`(빌드 중 모든 프로세스의 최대 메모리), `build`(minify
  켬/끔, 디스크 캐시 있음), `rebuild`(한 프로세스에서 파일 하나를 고친 뒤), `dev`(첫 화면까지, 저장에서 화면까지, 메모리).
- 모두 같은 설정이다: ES2022, 소스맵, `NODE_ENV=production`, 이미지는 파일로. 도구마다 따로 해 준 것은 표 아래에 적힌다.
- 결과는 실행해 본다. 앱은 headless Chromium에서 열어 글자, 이미지, 스타일을 확인하고 라이브러리는 Node에서 쓴다. 동작하지 않는 출력은
  순위에 넣지 않는다.
- 부하 규칙과 표는 React Native 비교와 같다(`scripts/lib/bench-report.mjs`): 부하가 코어 수의 4분의 1을 넘으면 시간은 재지 않고, 순서를
  번갈아 가며 재고, 첫 바퀴는 버리고, 값의 범위가 겹치면 같은 순위다. `--force`는 시험용이고 표에 그렇게 적힌다.
- 한 프로젝트만, 또는 몇 도구만 잴 수 있다: `--projects small --bundlers zntc,vite`.

결과 폴더에 `results.json`(모든 값, 버전, 기기, 부하)과 `results.md`(표)가 남는다.

### 결과 (2026-12-27)

Apple M4 Max, Node.js 26.9, ZNTC는 a2241bfc3(0.1.10 다음의 개발 상태). `-`는 지원하지 않거나, 출력이 동작하지 않거나, 재지 않은 것이다.
모든 출력을 브라우저(라이브러리는 Node)에서 실행해 보았다.

**크기** (minify, 굵은 글씨는 가장 작은 값과 0.5% 안의 값)

| JS, kB | ZNTC | esbuild | Rolldown | Rspack | Bun | Vite | webpack | Rollup | Rsbuild | Parcel 2 | Parcel 3α |
| --- | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: |
| 작은 앱 | 229.3 | 225.5 | 222.2 | 225.4 | **216.2** | 223.2 | 225 | 224.9 | 225.5 | 227.8 | 230.1 |
| 라이브러리 | 2.1 | 2.4 | **2.0** | 4.8 | 2.6 | 2.6 | 5.0 | 2.1 | - | - | - |
| app-1000 | **788.9** | 892.9 | 866.7 | 810.5 | 799.5 | 797.6 | 818.6 | 803.1 | 835.9 | 869.2 | 983.9 |
| react-dashboard | **8,313** | 9,424 | 9,254 | **8,279** | 8,403 | **8,289** | 8,617 | **8,318** | 8,524 | - | - |
| app-10000 | **5,042** | 5,765 | 5,587 | 5,195 | 5,187 | 5,115 | 5,252 | 5,139 | 5,433 | - | 6,363 |

| JS gzip, kB | ZNTC | esbuild | Rolldown | Rspack | Bun | Vite | webpack | Rollup | Rsbuild | Parcel 2 | Parcel 3α |
| --- | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: |
| 작은 앱 | 73.5 | 71.9 | 69.3 | 72 | **68.3** | 70.1 | 71.4 | 70.7 | 72.5 | 72.7 | 74.4 |
| 라이브러리 | 1.5 | 1.9 | 1.5 | 2.9 | 2.0 | 1.8 | 2.8 | **1.5** | - | - | - |
| app-1000 | 208 | 243.7 | 208.9 | 208.4 | 219.3 | 206.9 | 207.2 | 208.7 | 204 | 211 | **198.8** |
| react-dashboard | 1,068 | 1,366 | **983.1** | 1,006 | 1,115 | 994.1 | 1,068 | 1,067 | 1,020 | - | - |
| app-10000 | 1,376 | 1,666 | 1,398 | 1,381 | 1,506 | 1,377 | 1,380 | 1,379 | **933.5** | - | 1,294 |

패키지 229개를 1,491가지로 불러와 minify 한 ES 모듈(`compare-packages.mjs --bundlers`):

| | ZNTC | esbuild | Rolldown | Rspack | Bun |
| --- | --: | --: | --: | --: | --: |
| 맞음 | **1,291** | 1,221 | 1,270 | 1,213 | 1,255 |
| 다른 둘 이상이 맞는데 틀림 | **0** | 11 | 14 | 26 | 27 |
| 패키지 전체, gzip kB (540가지) | 17,759 | 18,297 | 17,048 | **16,672** | 17,973 |
| 이름 하나, gzip kB (670가지) | 9,036 | 10,697 | **8,721** | 8,795 | 10,073 |

**시간** (중앙값, 굵은 글씨는 가장 빠른 것). 조용한 기계가 아니었다. 다른 작업이 코어의 28%(중앙값), 많을 때 60%를 쓰고 있었다. 그래서 절대값은
조금 길고, 두 배보다 작은 차이는 믿지 않는 것이 좋다.

프로덕션 빌드 (minify, 캐시 없음):

| | ZNTC | esbuild | Rolldown | Rspack | Bun | Vite | webpack | Rollup | Rsbuild | Parcel 2 | Parcel 3α |
| --- | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: |
| 작은 앱 | 431 ms | 72 ms | 96 ms | 127 ms | **24 ms** | 207 ms | 1.54 s | 565 ms | 180 ms | - | - |
| 라이브러리 | 63 ms | **34 ms** | 63 ms | 147 ms | 48 ms | 156 ms | 730 ms | 119 ms | - | - | - |
| app-1000 | 200 ms | 228 ms | 146 ms | 229 ms | **77 ms** | 225 ms | 2.13 s | 24.8 s | 264 ms | 2.54 s | 251 ms |
| app-10000 | 1.40 s | 1.56 s | 765 ms | 1.38 s | **713 ms** | 1.04 s | - | - | 1.36 s | - | 1.23 s |
| react-dashboard | 9.52 s | 1.87 s | 954 ms | 1.40 s | **760 ms** | 1.37 s | - | - | 1.94 s | - | - |

프로덕션 빌드 (디스크 캐시가 차 있을 때):

| | ZNTC | Rspack | webpack | Rsbuild | Parcel 2 |
| --- | --: | --: | --: | --: | --: |
| 작은 앱 | 448 ms | **74 ms** | 275 ms | 129 ms | - |
| 라이브러리 | **61 ms** | 69 ms | 252 ms | - | - |
| app-1000 | 296 ms | 289 ms | 521 ms | **173 ms** | 318 ms |
| app-10000 | 2.25 s | 8.16 s | - | **643 ms** | - |
| react-dashboard | 10.8 s | **757 ms** | - | 985 ms | - |

개발 서버 (빈 캐시로 켜서 첫 화면까지, 저장에서 화면까지). esbuild는 페이지를 다시 읽는다:

| | ZNTC | esbuild | Rspack | Bun | Vite | webpack | Rsbuild | Parcel 2 |
| --- | --: | --: | --: | --: | --: | --: | --: | --: |
| 작은 앱: 첫 화면 | 414 ms | **143 ms** | 210 ms | - | 371 ms | 1.02 s | 266 ms | 823 ms |
| 작은 앱: 컴포넌트 저장 | 113 ms | 143 ms | 62 ms | - | 128 ms | 104 ms | **60 ms** | 82 ms |
| 작은 앱: CSS 저장 | 61 ms | 39 ms | 31 ms | - | **14 ms** | 68 ms | 27 ms | 133 ms |
| app-1000: 첫 화면 | 545 ms | 435 ms | 754 ms | **369 ms** | 1.82 s | 2.29 s | 497 ms | 3.33 s |
| app-1000: 컴포넌트 저장 | 118 ms | 388 ms | 88 ms | **2.8 ms** | 126 ms | 171 ms | 87 ms | 93 ms |
| app-1000: CSS 저장 | 72 ms | 182 ms | 60 ms | **4.2 ms** | 19 ms | 121 ms | 58 ms | 110 ms |
| app-10000: 첫 화면 | 3.91 s | 1.98 s | 7.02 s | **1.65 s** | 33.4 s | - | 2.32 s | - |
| app-10000: 컴포넌트 저장 | 486 ms | 1.85 s | 297 ms | **7.2 ms** | 121 ms | - | 216 ms | - |
| app-10000: CSS 저장 | 443 ms | 1.29 s | 280 ms | **23 ms** | 111 ms | - | 200 ms | - |
| react-dashboard: 첫 화면 | 11.6 s | 2.51 s | 629 ms | - | 2.60 s | - | **577 ms** | - |
| react-dashboard: 컴포넌트 저장 | 2.81 s | 1.23 s | **76 ms** | - | 88 ms | - | 81 ms | - |
| react-dashboard: CSS 저장 | 2.74 s | 1.04 s | 46 ms | - | 99 ms | - | **33 ms** | - |

한 프로세스에서 파일 하나를 고친 뒤의 빌드 (minify):

| | ZNTC | esbuild | Rolldown | Rspack | Bun | Vite | webpack | Rollup | Rsbuild |
| --- | --: | --: | --: | --: | --: | --: | --: | --: | --: |
| 작은 앱 | - | 16 ms | 39 ms | 83 ms | **9.4 ms** | 63 ms | 331 ms | 173 ms | 121 ms |
| 라이브러리 | 2.5 ms | 5.9 ms | 4.0 ms | 20 ms | **2.2 ms** | 20 ms | 45 ms | 8.7 ms | - |
| app-1000 | 95 ms | 167 ms | 90 ms | 235 ms | **70 ms** | 120 ms | 706 ms | - | 234 ms |
| react-dashboard | - | 994 ms | 842 ms | - | **646 ms** | 1.07 s | - | - | 2.31 s |

**메모리** (프로덕션 빌드의 최대값, MB)

| 메모리, MB | ZNTC | esbuild | Rolldown | Rspack | Bun | Vite | webpack | Rollup | Rsbuild | Parcel 2 | Parcel 3α |
| --- | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: |
| 작은 앱 | 168 | 98 | 131 | 154 | **45** | 201 | 549 | 507 | 178 | 485 | 60 |
| 라이브러리 | 85 | 21 | 94 | 119 | **17** | 133 | 316 | 119 | - | - | - |
| app-1000 | 295 | 256 | 219 | 262 | **108** | 287 | 698 | 2,039 | 407 | 1,552 | 113 |
| react-dashboard | 1,654 | 2,221 | 1,177 | 1,208 | **857** | 1,509 | 5,865 | 3,959 | 1,295 | - | - |
| app-10000 | 907 | 1,164 | 715 | 743 | 461 | 754 | 2,164 | - | 855 | - | **380** |

개발 서버는 react-dashboard에서 첫 화면 뒤에 ZNTC 2.5 GB, esbuild 1.8 GB, Vite · Rspack · Rsbuild 0.4~0.5 GB를 쓴다. 14번 저장하면 ZNTC는
3.8 GB가 된다.

**ZNTC가 뒤지는 곳과 까닭**

1. **react-dashboard의 빌드와 개발 서버**: Rolldown보다 빌드가 열 배, Rspack보다 저장이 서른 배 넘게 느리다. CSS Modules · Sass · PostCSS 가운데 하나라도
   쓰면 앱 전체(여기서는 파일 24,249개)를 따로 복사하고 시작하는데, 이것이 가장 의심된다(복사만 따로 재지는 않았다). CSS Modules가 없는 app-10000은
   1.4초다. 저장마다 드는 2.8초의 까닭은 아직 모른다.
2. **디스크 캐시**: app-1000, app-10000, react-dashboard에서 캐시를 쓰는 쪽이 더 느리다. 작은 앱과 라이브러리에서는 차이가 없다.
3. **react-dashboard의 gzip (Rolldown의 1.09배)**: Rolldown의 minifier는 한 번만 부르는 함수를 부르는 자리에 넣는다. ZNTC가 만든 번들을 그 minifier로
   줄이면 978 kB로 Rolldown(971 kB)과 같다.
4. **이름 하나만 쓸 때 (Rolldown의 1.04배)**: `export const load = getLoad(parse, …)`처럼 함수를 돌려주기만 하는 호출을 해로울 수 있다고 보고 남긴다
   (cheerio, d3).

읽을 때 알아 둘 것:

- react-dashboard에서 Parcel 2는 빌드가 실패하고(`Asset was skipped or not found`), Parcel 3 알파는 minify 한 출력이 시작할 때 멈춘다. Bun의 개발
  서버는 CSS Modules를 쓰는 앱(작은 앱, react-dashboard)에서 `import_…_module is not defined`로 멈춘다.
- Rspack의 app-10000 캐시 빌드(8 s)와 개발 서버(메모리 4~18 GB)는 이 비교의 설정 탓일 수 있다. 같은 코어를 쓰는 Rsbuild는 훨씬 빠르고 작다.
- app-10000에서 Rsbuild의 gzip만 유독 작다. Brotli로는 차이가 없다(Rsbuild 628 kB, ZNTC 623 kB).
- Bun의 저장 시간은 몇 ms라서 시계를 맞추는 오차(1~2 ms)와 비슷하다.
- ZNTC의 `watch()`는 CSS Modules를 쓰는 앱을 받지 않아서, 고친 뒤의 빌드를 재지 못했다.

## React Native 번들러 비교

같은 앱에서 ZNTC, Metro, Re.Pack(Rspack)을 번갈아 잰다. 기본 테스트에는 들어 있지 않다.

```bash
node scripts/bench-rn.mjs --out <결과 폴더> \
  --app bare=examples/react-native-bare --app large=examples/react-native-large --app <다른 앱 폴더>
```

- 재는 것: 개발 서버를 켜서 첫 번들을 받기까지(빈 캐시, 남아 있는 캐시), 저장에서 갱신 메시지까지, 서버와 작업 프로세스의 메모리,
  릴리스 번들의 시간과 JavaScript, Hermes 바이트코드, 소스맵 크기.
- 앱에 설치된 번들러만 잰다. 아무것도 내려받지 않는다. Re.Pack 개발 서버는 앱에서 `@react-native/community-cli-plugin`이 보여야 켜진다.
  이 저장소의 예제에서는 보이지 않으므로, 예제를 복사해서 그 패키지를 `node_modules/@react-native`에 연결하고 잰다.
- 한 바퀴마다 순서를 뒤집고, 첫 바퀴는 버린다. 중앙값과 가장 낮은 값, 가장 높은 값을 적는다(`--runs`, 기본 5번).
- 캐시는 임시 폴더에 두므로 평소에 쓰는 Metro 캐시는 건드리지 않는다.
- 부하가 코어 수의 4분의 1을 넘으면 시작하지 않는다(`--max-load`). 잴 때마다 다른 작업이 코어를 15% 넘게 쓰면 기다리고(`--max-busy`),
  5분이 지나도 그대로면 그때까지의 결과만 남기고 멈춘다.
- 재는 동안 앱의 `react-native.config.js`와 `App.tsx`(`--edit`)를 바꾸고 끝나면 되돌린다.

결과 폴더에 `results.json`(모든 값, 버전, 기기, 부하)과 `results.md`(표)가 남는다. 표의 마지막 두 칸은 1위와 ZNTC의 순위이고, 값의 범위가
겹치면 같은 순위로 본다.

## 기타 벤치 / 분석
- `bench.ts` / `pipeline.ts` — 합성 벤치 (200 모듈, 단계별 시간)
- `napi-bench.ts` — NAPI 콜백 hot-path (`zig build bench-callback` 와 한 쌍)
- `minify-bench.ts` / `size-gap.ts` / `tree-shake-size.ts` — 사이즈/미니파이 vs esbuild/rolldown
- `mangler-property.ts` — property mangler 안정성 fuzz
- `transpile-conformance.ts` — TS strip + 다운레벨 정합성

## 통합 테스트 실행 위치
- 통합 테스트는 항상 `tests/integration/` cwd 에서 실행. 루트에서 `bun test` 하면 fixture 경로가 어긋나서 깨짐.
- e2e 도 `tests/e2e/` cwd 에서. Playwright 가 자체 server fixture 를 띄움.

## CI
- 파서·변환기 등 일반 컴파일러 변경의 최대 job 수는 PR/main 모두 17개다. 네이티브·빌드·플랫폼 관련 변경, 미분류 경로, 주간/수동 전체 검사는 최대 22개다. CLI와 NAPI를 병렬 빌드하기 위해 기존 16/21개에서 Ubuntu job 하나를 추가했다. 성능 라벨, 문서 배포, 릴리스 및 최적화 모드 canary는 별도다.
- `ci.yml` 한 실행에서 유닛·Test262·통합·E2E·패키지 검사를 관리한다. 별도 `integration.yml`과 `test262.yml`은 제거했다.
- Ubuntu의 `prepare-cli`와 `prepare-packages`는 baseline CPU의 CLI와 NAPI를 각각 한 번씩 병렬 빌드한다. NAPI가 끝나면 같은 job에서 JS/dts·웹/RN/배포 어댑터를 만든다. API·패키지 설치·배포 검사는 NAPI 쪽만, 실제 프로젝트 smoke는 CLI 쪽만 기다린다. 통합·E2E는 양쪽 산출물을 기다린다. CLI/core/web/RN/어댑터 결과를 분리해 한 제품의 빌드 실패가 무관한 검사를 생략시키지 않도록 한다.
- 일반 실행에서 macOS는 native CLI/NAPI 빌드, NAPI watch 중단·재시작, Node `fs.watch`의 config/env/app 변경 감지, kqueue·HTTP/TLS·watch/HMR 통합 12개 파일을 검사한다. API/CLI의 전체 묶음과 Zig Debug 유닛 검사는 Ubuntu가 매번 담당하고, macOS에서는 `extended_platforms`일 때 실행한다. watcher를 시작하지 않는 HMR 코드 생성 2개 파일(`napi-dev-jsx-binding`, `napi-lazy-dev-hmr`)도 같은 확장 실행으로 옮긴다. macOS 앱 빌드는 해당 OS 테스트의 준비 단계이며 React Native 패키지 빌드는 확장 실행에만 필요하다.
- macOS NAPI는 baseline CPU로 한 번 빌드하고 watch 검사와 별도 darwin-arm64 package smoke가 공유한다. 설치 검사는 Ubuntu산 JS/dts와 실제 macOS 바이너리를 함께 설치·실행한다. 이 소비자만 macOS 산출물을 기다리며 다른 ABI의 package smoke는 독립 실행한다. macOS native CPU 검증은 CLI fast에서 매번, Debug에서 확장 실행 때 유지한다.
- 일반 PR/main의 실제 패키지 설치 검사는 Linux x64 glibc·musl, Windows x64, macOS arm64의 대표 4종이다. 확장 실행은 Linux arm64 glibc·musl, Intel macOS, Windows ia32를 더해 8종을 검사한다. `ci-plan.mjs`가 알려진 portable 경로만 축소하며 새/미분류 경로는 보수적으로 확장한다. 드물게 실행되는 ABI에서만 생기는 회귀는 관련 경로 검사·주간 검사·릴리스 검사에서 발견할 수 있다.
- 번들러에서는 직접 OS 기능을 호출하지 않는 7개 분석 파일만 대표 검사로 분류한다: `tree_shaker/{cjs_patterns,module_effects,import_records,const_materialize,re_export_namespace}.zig`, `graph/{cycles,import_usage}.zig`(`src/bundler/` 기준). 디렉터리 전체를 예외로 두지 않으며 파일 IO·resolver·mutex·공용 graph helper와 새 파일은 확장 검사를 유지한다. 두 종류가 함께 바뀌어도 확장 검사이며, 주간/수동 전체 검사와 릴리스 검사 범위는 유지한다.
- Linux CLI fast의 CPU 프로필은 `prepare-cli`의 baseline 빌드로 통일하며 draft·core-only 변경에서도 실행한다. Linux native CPU 검증은 Debug·safe에서 유지하고 Windows fast도 유지한다. CLI 산출물은 통합/E2E·실제 프로젝트 smoke가 선택된 `integration=true` 실행에서만 업로드하며 draft·core-only에서는 빌드 검증만 수행한다. CLI 빌드와 필요한 산출물 업로드는 NAPI·JS 빌드 실패와 독립적으로 실행한다.
- `ci.yml`의 `prepare-cli`, `prepare-packages`, `macos-native`, `wasm`, `release-build`, `napi-package-smoke`는 컴파일에 필요한 `vendor/mimalloc`·`vendor/boringssl`만 checkout한다. 기존 바이너리를 소비하는 linux-x64-gnu·darwin-arm64 패키지 검증은 일반 소스만 checkout한다. Debug job도 macOS 및 `test262=false`인 Ubuntu에서는 두 vendor만 받고, `test262=true`인 Ubuntu만 Test262 corpus를 추가로 받는다. 기존 Debug CLI로 corpus를 검사하므로 추가 컴파일이 없으며, 유닛 테스트 실패 뒤에도 corpus 검사는 독립적으로 실행한다.
- WASM은 두 바이너리를 한 Zig 명령으로 만들고 wrapper/dts와 함께 업로드한다. 실행 테스트가 실패해도 준비된 산출물의 배포 검사는 계속 수행한다.
- `scripts/ci-plan.mjs`가 matrix와 실행 대상을 계산한다. 계산과 Zig/JS lint는 하나의 job에서 수행하며, 감사 실패가 나머지 빌드·검사를 막지 않는다. `node --test scripts/ci-plan.test.mjs`로 변경 경로·draft·ready·수동 실행 조건을 검증한다.
- 패키지 최상단 README/CHANGELOG/LICENSE 및 changeset 문서만 수정하면 가벼운 검사 1개만 실행한다. 테스트 Markdown fixture는 이 예외에 포함하지 않는다. 기존 docs/문서 사이트/루트 Markdown 전용 변경은 CI trigger에서 제외한다.
- draft PR은 기존처럼 core/Test262를 검증하고 통합/E2E는 준비 완료 후 실행한다. ready 전환은 이전 run을 취소할 수 있으므로 core/Test262도 다시 선택한다.
- 수동 `CI` 실행의 suite는 `all`, `integration`, `test262`를 지원한다. 매주 월요일 04:37 UTC에는 전체 suite와 확장 플랫폼을 검사한다. 수동/주간 실행의 concurrency group은 자동 CI와 분리해 main 검사 또는 주간 검사를 서로 취소하지 않는다.
- `ci-maintenance.yml`은 병합 커밋에 대응하는 main push CI가 시작된 것을 확인한 뒤 해당 PR의 첫 CI 실행만 취소한다. workflow ID·경로·저장소·head SHA와 PR 연결을 검증하며, 연결 정보가 비어 있으면 커밋 연결과 해당 head 브랜치의 유일한 PR 이력까지 확인한다. 모호한 대상, 재실행, Release·Canary·Benchmark·수동 실행은 취소하지 않는다. main 시작과 취소는 원자적 작업이 아니므로 main이 이후 다른 push로 취소될 때는 최신 main CI가 검증을 이어받는다.
- 같은 유지 관리 workflow는 병합된 PR의 모든 관련 실행이 끝난 뒤 정확한 `refs/pull/N/merge` 캐시 ID만 삭제한다. main·열린 PR·병합 없이 닫힌 PR의 캐시는 보존한다. PR 종료와 workflow 완료 이벤트로 정리하며 늦게 저장된 캐시는 매일 05:53 UTC 및 수동 sweep으로 다시 확인한다. 수동 실행은 `dry_run=true`가 기본이고 `false`로 실행하면 실제 정리한다. 쓰기 권한이 있는 job은 workflow 자신의 신뢰된 커밋만 checkout하며 PR 코드나 artifact를 실행하지 않는다. `node --test scripts/ci-maintenance.test.mjs`로 대상 오인·API 실패·실행 경합·페이지 누락을 검증한다.
- GitHub 목록의 건수와 페이지가 어긋나면 처음부터 최대 3회 조회한다. 계속 불완전한 PR은 남은 캐시를 보존하고 `deferredPulls`로 기록해 다음 이벤트에서 다시 확인하며, 전체 sweep의 다른 PR은 각각 검증해 처리한다. 최초 전체 캐시 목록 누락이나 권한·API 오류는 유지 관리 실패로 보고한다.
- 일일/수동 sweep은 main의 `setup-zig-cache-v2-*` 빌드 캐시도 정리한다. 실행 번호·시도 번호만 제외한 전체 key prefix와 GitHub cache version을 한 계열로 보므로 job·OS·arch·Zig 버전·CPU/ABI/최적화 profile을 합치지 않는다. 계열별 최신 2개와 생성 후 8시간이 지난 세대 중 최신 2개(생성 시각 동률 포함), 최근 8시간 내 생성·접근한 캐시를 보존한다. 현재 모든 빌드가 [GitHub-hosted job의 최대 6시간](https://docs.github.com/en/actions/reference/limits) 안에 실행되는 점을 고려한 여유이며, self-hosted 도입 시 유예 시간을 재검토해야 한다. 캐시를 저장한 실행이 진행/대기/재실행 중이거나 확인되지 않으면 보류하고, 삭제 직전 전체 계열·ID·최근 접근·실행 상태를 다시 확인한다. Bun·Zig 설치 캐시와 다른 ref는 이 정책의 대상이 아니다. 결과의 `mainCaches`에 후보·실제 삭제·보존·보류 ID를 따로 기록하며 `scripts/main-cache-retention.test.mjs`로 이 경계를 검증한다.
- `.github/actions/setup-zig`는 빌드가 모두 action 관리 캐시를 쓰게 하고 상한을 4 GiB로 둔다. 병렬 Ubuntu CLI/NAPI는 서로 다른 job과 캐시를 쓰며, 같은 job의 여러 Zig 빌드는 순차 실행한다. 크기 초과로 캐시가 비워지는지 로그를 확인한다. 개발자의 병렬 빌드용 `package.json`의 별도 NAPI 캐시 경로는 유지한다.
- `build-canary.yml`: 추가 safe/small 5개 조합은 매주 월요일 04:17 UTC와 수동 실행으로 검증한다. 해당 workflow/공통 Zig·vendor checkout action 변경 PR에서도 실행한다. CLI 빌드에는 `vendor/mimalloc`·`vendor/boringssl`만 checkout하고 사용하지 않는 Test262 corpus는 받지 않는다.
- `release.yml`: 9개 플랫폼별 NAPI/CLI 빌드 산출물로 실제 npm tarball 설치·ESM/CJS API 및 CLI 실행을 검사한다. 공용 JS/dts와 검증 manifest는 Linux x64 glibc 빌드 job에서 함께 준비해 별도 wrapper job 없이 18개 job으로 검증한다. Windows arm64도 x64에서 cross-build한 산출물을 ARM runner에서 실행한다. 전 플랫폼 검사가 통과해야 npm/GitHub 배포가 가능하며, 실제 배포는 버전 태그에서만 실행한다.
- CI와 릴리스의 musl 설치 검사는 `docker run`으로 같은 Alpine 이미지에서 실행한다. 별도 Docker 보조 action 이미지를 준비하지 않으며 설치/API/CLI 검사의 실패 코드는 그대로 job 실패로 전달한다.
- `scripts/ci-install-deps.sh`: job별 Bun workspace 필터를 관리한다. root fixture 의존성은 유지하며, integration은 조용한 test skip을 막기 위해 benchmark workspace도 설치한다. 테스트 의존성을 추가할 때 프로필과 실제 실행/skip 수를 함께 확인한다.
- `docs.yml`은 문서 배포에 사용하며 두 vendor만 checkout해 WASM과 문서를 빌드한다. 사용하지 않는 Test262 corpus는 받지 않는다. `napi-leak-gate.yml`은 수동 누수 진단에 사용한다.
- fast 빌드에서만 깨지는 회귀가 존재 → debug 통과해도 CI 실패 시 `-Doptimize=fast` 로 로컬 재현 필수
