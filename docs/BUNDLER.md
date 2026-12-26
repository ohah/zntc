# ZNTC Bundler Design

번들러 상세 설계 문서.

## 경쟁 환경

- **Rolldown** (Rust, oxc 기반): Vite 생태계 백업, Rollup+esbuild 대체 목표. Rollup 플러그인 호환
- **esbuild** (Go): 속도 기준점, 범용 번들러, 플러그인 제한적
- **Bun** (Zig+C++): 런타임 내장 번들러, 속도 최우선
- **Turbopack** (Rust, SWC 기반): Next.js 전용, 증분 컴파일 특화

## ZNTC 번들러 포지셔닝

- **전략: 품질 먼저 → 속도 추가 (방법 B)** — Rollup→Rolldown 전략을 Zig로
  - 1단계: 정확한 파서/트랜스포머 (✅ 완료, Test262 100%)
  - 2단계: 정확한 tree-shaking/스코프 호이스팅 (Rollup 알고리즘 참고)
  - 3단계: Arena + SIMD + 멀티스레드로 속도 확보 (알고리즘 타협 없이)
- **핵심 목표**: React Native 지원 (Metro 대체), ESM 순서 보장, WASM 임베디드 번들러
- **트레이드오프**: 코드베이스 최소화보다 정확도+기능 우선. 기능이 늘면 코드는 커짐을 수용

## Phase별 기능 분류

```
Phase B1: 기반 (✅ 완료)          Phase B2: 핵심 (✅ 대부분 완료) Phase B3: 고급
─────────────────                 ──────────────────          ──────────────
✅ 모듈 해석 (Node/TS)            ✅ CJS interop (입력)        플러그인 시스템
  ├ node_modules 탐색              ├ require() 감지/래핑        ├ resolve/load/transform 훅
  ├ package.json exports           ├ __commonJS/__toESM         ├ renderChunk/generateBundle/lifecycle 훅
  ├ tsconfig paths/baseUrl         └ ExportsKind 승격           ├ Plugin Context API (emitFile 등)
  └ 조건부 exports                                              ├ Rollup 플러그인 호환
✅ package.json browser 필드      ✅ Top-level await            └ Vite/Rollup 어댑터
  └ disabled 파일 → 빈 모듈       ✅ Code splitting            로더 시스템 (esbuild/Rolldown 호환)
✅ Node 빌트인 빈 모듈 대체         ├ BitSet 도달 가능성        ├ JSON (named export 지원)
  └ --platform=browser 시           ├ 공통 청크 자동 추출       ├ Text / Base64 / DataURL
    (disabled) CJS wrapper          ├ 멀티 파일 emitter         ├ Binary (Uint8Array)
✅ 모듈 그래프                       └ CLI --splitting          ├ File/Asset (해시 파일명)
  ├ 정적 import/export             개발 서버 + HMR              ├ Copy / Empty
  ├ 순환 참조 감지                  ├ ✅ HTTP + WS + Live Reload └ CLI: --loader:.ext=type
  └ 동적 import                    ├ ✅ 모듈 그래프 파일 감시  특수 기능
✅ 단일 파일 번들 생성              ├ ✅ 에러 오버레이 + 소스맵  ├ import.meta.glob (Vite 호환)
  └ 진입점 → 단일 출력             ├ ✅ import.meta.hot + FR    ├ Dynamic import variables
✅ 스코프 호이스팅                  └ ✅ CSS 핫 리로드           ├ Web Worker 번들링
  ├ 변수 이름 충돌 해결                                          └ Virtual modules (\0 prefix)
  ├ ESM 실행 순서 보장                                          CLI 옵션 확장
  └ CJS 호환 래핑                                                ├ --banner/--footer
✅ Tree-shaking (모듈 수준)                                      ├ --analyze (번들 사이즈)
  ├ export 사용 추적                                             ├ --minify-{whitespace|ids|syntax}
  ├ @__PURE__ / @__NO_SIDE_EFFECTS__                             ├ --watch-delay
  ├ sideEffects 필드                                             ├ --log-level
  └ cross-module 전파                                            ├ --legal-comments
                                                                 ├ --inject:file
                                                                 └ --target (엔진 버전)
                                                                React Native 지원
                                                                 ├ Metro 호환 해석
                                                                 ├ 플랫폼 확장자 (.ios/.android)
                                                                 ├ polyfill 주입
                                                                 └ Hermes 타겟 최적화
                                                                CSS 번들링 ✅
                                                                 ├ @import 인라이닝, 조건 유지 (css_scanner.zig)
                                                                 ├ 별도 .css 파일 emit (css_emitter.zig)
                                                                 ├ url() 자산 방출 + 재작성
                                                                 ├ Lightning CSS minify (optional)
                                                                 └ CSS modules (후순위)
```

## Native `await using` 모듈 경계

네이티브 `await using`은 자원을 선언한 **모듈의 평가가 끝날 때** 해제하고,
해제가 완료된 뒤 그 모듈을 import한 코드가 실행되어야 합니다. 이런 모듈을
다른 모듈과 한 파일의 본문으로 합치거나 일반 factory의 변수 대입으로 바꾸면
해제 순서와 비동기 작업 순서, export의 live binding 및 TDZ가 달라질 수 있습니다.

native `using`과 top-level `await`를 지원하는 타깃의 단일 ESM 출력은 다음과 같이
사용합니다. API에서는 `format: 'esm'`, `target: 'esnext'`, `outfile`을 지정합니다.

```sh
zntc --bundle src/main.mjs --format=esm --target=esnext -o dist/main.mjs
```

각 원본 모듈은 별도 lexical environment에서 평가합니다. 모듈의 비동기 해제가
완료되어야 importer의 평가가 진행되며, 순환 참조의 초기화 전 접근과 live export를
유지합니다. 정적·동적 import가 같은 모듈을 가리키면 평가와 자원 해제를 공유합니다.
이 경로는 내부 JavaScript ESM 그래프를 대상으로 합니다. 외부 정적 의존성,
CommonJS/JSON 모듈, `export *`·namespace re-export, 직접 `eval`, 모듈 수준의
미해결 `arguments`, 중첩 블록의 native `await using`이 포함된 그래프는 이 방식의
지원 대상이 아니며 아래 모듈별 출력 또는 진단 정책을 따릅니다.
공개 entry를 내부에서 다시 namespace import 또는 동적 import하는 경로도 실제
출력 모듈과 내부 namespace의 동일성을 보장하지 못하므로 단일 파일에서 거부합니다.

모듈별 native ESM 출력은 명시적으로 선택합니다.

```sh
zntc --bundle src/main.mjs --format=esm --target=esnext \
  --preserve-modules --preserve-modules-root=src --outdir dist \
  --out-extension:.js=.mjs
```

API에서는 다음과 같습니다.

```ts
import { resolve } from 'node:path';
import { build } from '@zntc/core';

const sourceRoot = resolve('src');
await build({
  entryPoints: [resolve(sourceRoot, 'main.mjs')],
  format: 'esm',
  target: 'esnext',
  preserveModules: true,
  preserveModulesRoot: sourceRoot,
  outdir: 'dist',
  outExtension: '.mjs',
  write: true,
});
```

이 모드는 `main.mjs` 하나뿐 아니라 각 의존 모듈 및 필요한 가상 helper 파일을
`dist`에 출력하고 실제 상대 ESM import/export로 연결합니다. API의 `outputFiles`
전체를 보존해야 하며, `outfile` 하나나 `inlineDynamicImports`로 보장하는 단일파일
출력을 대신하는 자동 fallback이 아닙니다.

출력 이름은 원본의 폴더 구조를 따릅니다. `preserveModulesRoot` 아래의 파일은 그 폴더에서, 나머지는
출력에 들어간 모든 파일이 함께 속한 가장 안쪽 폴더에서 이름을 시작합니다. root가 `src`이면
`src/button/index.js`는 `button/index.js`, `node_modules/dep/index.js`는 그대로
`node_modules/dep/index.js`입니다. 이름에 `..`가 들어가지 않으므로 출력 폴더 밖에는 쓰지 않습니다.
플러그인의 가상 모듈과 helper 파일은 출력 폴더 바로 아래에 놓입니다. `--entry-names`와
`--chunk-names`는 이 모드의 모듈 파일에는 적용되지 않습니다.

각 파일은 원본 모듈이 자기 안에서 선언한 이름을 모두 내보냅니다. 번들 안에서 쓰지 않는 이름도
남으며 `--minify`도 지우지 않습니다. 다시 내보내기만 하는 이름은 원본 모듈이 출력에 없으면
함께 빠집니다. JSON 모듈은 같은 이름의 스크립트와 겹치지 않도록 확장자를 남겨 `data.json.js`가
됩니다.

선택된 출력에서 native 비동기 자원 모듈의 경계가 사라지는 조합은
`top_level_await_target` / `ZNTC0001` 오류와 위 대안을 반환하고 해당 JS를 게시하지
않습니다. native 선언을 그대로 보존할 수 있는 유일한 unwrapped ESM entry와
함수 안의 `await using`, 일반 top-level `await`는 이 이유로 거부하지 않습니다.
지원하지 않는 타깃으로 이미 낮춘 async 초기화는 기존 TLA readiness/진단 정책을
따릅니다. 네이티브 선언이 남는 CJS 등의 출력은 native ESM 경계로 간주하지 않습니다.

## 모듈 설계 (책임 분리)

```
src/bundler/
  │
  ├─ mod.zig              # 번들러 엔트리 (파이프라인 오케스트레이션만)
  │
  ├─ resolver.zig         # 모듈 해석 (경로 → 파일)
  │   입력: import 경로 + 현재 파일 위치
  │   출력: 절대 파일 경로 (+ 알려진 query suffix 재부착)
  │   책임: node_modules, package.json, tsconfig paths, query-suffix strip/재부착
  │   의존: 파일시스템만. 파서 불필요.
  │
  ├─ graph.zig            # 모듈 그래프
  │   입력: 진입점 목록
  │   출력: 정렬된 모듈 목록 + 의존성 관계
  │   책임: DFS 순회, 순환 참조 감지, exec_index 부여
  │   의존: resolver + parser (파싱은 위임)
  │
  ├─ module.zig           # 모듈 단위 데이터
  │   입력: 파일 내용
  │   출력: AST + import/export 목록 + 심볼 테이블
  │   책임: 단일 모듈의 모든 정보 보유
  │   의존: parser, semantic analyzer
  │
  ├─ linker.zig           # 링킹 (스코프 호이스팅)
  │   입력: 모듈 그래프 + 각 모듈의 심볼
  │   출력: 글로벌 심볼 테이블 + 이름 충돌 해결
  │   책임: 심볼 바인딩, 이름 mangling, import→변수 교체
  │   의존: graph, module
  │
  ├─ tree_shaker.zig      # Tree-shaking
  │   입력: 링킹된 모듈 그래프
  │   출력: 사용/미사용 마킹
  │   책임: export 사용 추적, @__PURE__, sideEffects
  │   의존: linker
  │
  ├─ chunk.zig            # 청크 분할 (Code splitting)
  │   입력: tree-shaking된 모듈 그래프
  │   출력: 청크 목록 (어떤 모듈이 어떤 청크에)
  │   책임: 동적 import 분할, 공통 청크 추출
  │   의존: tree_shaker
  │
  ├─ emitter.zig          # 출력 생성
  │   입력: 청크 목록 + 링킹 정보
  │   출력: JS 파일 + 소스맵
  │   책임: exec_index 순서로 코드 배치, 런타임 로더 생성
  │   의존: codegen (기존 Phase 4 재사용)
  │
  ├─ css_scanner.zig      # CSS @import + url() 자산 추출기
  │   입력: CSS 소스 코드
  │   출력: CssImportRecord[] (specifier + span), CssUrlRecord[] (specifier + span + suffix)
  │   책임: @import/@charset/주석 스킵, 첫 non-import 규칙에서 중단.
  │        본문의 url()/image-set() 자산 참조 추출 (extractCssUrls)
  │
  └─ css_emitter.zig      # CSS 번들 생성
      입력: 모듈 그래프 + 엔트리 인덱스
      출력: 연결된 CSS OutputFile
      책임: DFS로 CSS 모듈 수집, exec_index 정렬, @import strip, 파일명 패턴,
           url() 자산 참조 재작성
```

설계 원칙:

- **단방향 의존**: resolver → graph → linker → tree_shaker → chunk → emitter
- **독립 테스트 가능**: 각 모듈이 입력/출력 명확, 다른 모듈의 내부를 모름
- **기존 코드 재사용**: parser, semantic, codegen, transformer를 도구로 위임

## CSS `url()` 자산 파이프라인 (#4466)

CSS 본문이 참조하는 자산(`url()` / `image-set()`)을 JS import 자산과 **동일한 파이프라인**으로
방출하고 CSS 의 url 을 재작성한다. 이전에는 url() 을 통째로 무시해 자산이 dist 에 나오지 않고
CSS 는 원문 그대로 남아 런타임 404(dangling)가 났다.

```
css_scanner.extractCssUrls   → CssUrlRecord[] (specifier + span + ?query#fragment suffix)
        ↓  (parseCssModule: @import record 뒤에 이어붙임)
ImportRecord{ kind = .css_url, span = url() 인자 구간 }
        ↓  (resolve_imports: 일반 모듈 해석과 동일 resolver)
asset Module (loader = .file / inline 시 .asset_dataurl)
        ↓  (css_emitter.appendCssBodyRewritingUrls)
url("./hero-a1b2c3d4.png")   ← span 구간만 치환, 나머지 바이트는 원문 보존
```

- **`.css_url` 은 JS 실행 의존성이 아니다.** 대상 asset 모듈은 그래프에 등록되어 파일로 emit
  되지만 `Module.dependencies` 에는 링크하지 않는다. 링크하면 asset 모듈(parseAssetModule 이
  module_type 을 `.js` 로 바꾼다)이 JS 청크 도달성 BFS 에 걸려 죽은 `__commonJS` 래퍼로 번들에
  실린다.
- **span 치환**: record 의 span 은 `url(` 과 `)` _사이_ 구간이라, 치환해도 `url(`/`)` 와 그 밖의
  모든 바이트(공백·주석·선언 순서)가 원문 그대로 보존된다.
- **재작성 결과**: `--public-path` 가 있으면 그 prefix + output_name, 없으면 **출력 CSS 파일
  위치 기준 상대경로**. 그래서 emitCssBundle 은 본문보다 출력 파일명을 **먼저** 정한다
  (파일명 패턴은 본문 내용에 의존하지 않으므로 순환 없음).
- **suffix 보존**: `?query` / `#fragment` 는 원문 그대로 다시 붙인다 (`url(./f.eot?#iefix)` →
  `url("./f-a1b2c3d4.eot?#iefix")`, IE9 훅). 단 data URL 로 인라인된 자산에는 붙이지 않는다 —
  data URL 뒤에 `?#iefix` 를 이어붙이면 URL 이 깨진다.
- **재작성 제외**(원문 그대로 통과): `url(#gradient)` (SVG filter/gradient 참조 — 파일 아님),
  `url(/abs.png)` (절대경로 = `public/` 디렉토리 규약), `url(https://…)` / `url(//cdn…)` /
  `url(data:…)` / `url(blob:…)` (external).
- **해석 실패는 warning** (Vite parity): 빌드를 세우지 않고 `Cannot resolve CSS url() asset —
left unchanged` 경고 후 원문을 흘려보낸다. CSS 의 url 은 빌드 타임에 해석되지 않아도 런타임에
  유효할 수 있고(서버가 따로 서빙 / 배포 스크립트가 나중에 복사), 여기서 실패시키면 지금까지
  멀쩡히 빌드되던 프로젝트가 업그레이드하자마자 깨진다.

### tsconfig `paths` 의 적용 범위 (#4607)

`paths` 는 **importer 디렉토리가 `node_modules` 세그먼트 아래면 적용하지 않는다.** tsc 는
`paths` 를 그 tsconfig 의 program 에 속한 파일에만 적용하고 program 의 기본 `exclude` 가
node_modules 다. esbuild·rolldown 실측도 동일하다. 없으면 catch-all `"*": ["src/*"]` 에서
의존 패키지가 자기 의존성 대신 앱 소스를 먹는다.

- 판정은 **순수 함수**(경로 텍스트)다. 모듈에 "program 소속" 을 **부여**하는 방식은 이 축에서
  세 번 시도해 세 번 다 철수했다 — 부여식은 ①그래프 입구마다(진입점·`--inject`·
  `--run-before-main`·폴리필·플러그인·`emitFile`) 값을 매겨야 하고 ②모듈당 값이 하나뿐인데
  여러 경로로 도달 가능하며 ③그래서 discovery 순서·cold/warm 에 따라 갈렸다.
- **realpath 를 부르지 않는다.** `preserve_symlinks=false`(기본)에서 `makeResult` 가 이미
  canonical 로 만들어 둔다. 워크스페이스 패키지가 node_modules 에 심링크만 걸린 경우 실제
  경로가 밖이라 종전대로 `paths` 를 받는 것도 이 덕분이다 (esbuild 동일).
- ⚠️ 세그먼트 단위로 본다 — `my-node_modules-thing/` 같은 디렉토리명에 걸리면 안 된다.
- ⚠️ `preserve_symlinks`(RN 프리셋 기본)에서는 **게이트를 끈다**. 그 모드는 경로를 canonical 로
  만들지 않는 게 목적이라 워크스페이스 패키지가 논리 경로 `.../node_modules/@scope/pkg/...` 로
  남는다 — 걸어 버리면 모노레포 빌드가 `paths` 를 잃고 하드 에러가 난다. 그 모드에서 판정하려면
  realpath 가 필요한데 그건 이 축에서 이미 무너진 길이라, 판정을 포기하고 종전 동작을 유지한다.
- ⚠️ `--fallback` **대상** 재해석 중에는 게이트를 우회한다. 대상은 사용자가 옵션에 쓴 지정자지
  importer 의 코드가 아니다 — 의존 패키지를 shim 하는 게 `--fallback` 의 주 용도인데, importer
  가 node_modules 안이라고 막으면 그 용도가 통째로 죽는다.
- ⚠️ NODE_PATH·`--node-paths` 로 들어온 vendor 디렉토리는 텍스트 규칙이 못 걸러 종전대로
  `paths` 가 적용된다 (알려진 한계, esbuild 도 동일한 형태).
- ⚠️ 앱 자체가 `node_modules/@co/app` 에 체크아웃되면 그 프로젝트의 `paths` 가 죽는다.
  **esbuild·rolldown 도 동일하게 실패한다**(실측) — 생태계 표준 동작이라 그대로 뒀다.

### bare 지정자 해석 순서 — alias > 형제 > paths > 패키지 (#4604)

CSS 스펙상 `url()` 의 상대 참조는 **스타일시트 자신의 URL** 이 base 다 → `url(logo.png)` 와
`url(./logo.png)` 는 같은 파일이어야 한다. `new URL(spec, import.meta.url)` 도 같다.
그런데 resolver 는 `./` 없는 지정자를 npm 패키지 이름으로 보므로, bare 는 node_modules 를
뒤지다 실패해 원문 emit → 404 였다.

`ResolveCache` 가 kind 와 철자를 보고(`urlRelativeFor`) `Resolver.url_relative` 를 켜면
`Resolver.resolveInner` 가:

1. `--alias` 를 **원문 철자**에 먼저 적용한다 (사용자가 명시한 강제 재작성).
2. alias 가 안 걸렸으면 `source_dir + specifier` 가 **정확히 그 이름의 파일**인지 본다 (`trySiblingExact`).
3. 없으면 tsconfig `paths` → node_modules 순으로 폴백한다.

**형제가 `paths` 와 패키지보다 앞선다**는 것이 이 수정의 전부다. URL 의 base 가 파일 자신이므로
형제가 곧 그 URL 의 대상이고, 나머지는 형제가 없을 때의 폴백이다. esbuild 실측과 같은 순서다.

> ⚠️ **`paths` 를 배제하지는 않는다.** #4604 의 2차 시도는 URL 참조에서 `paths` 를 통째로
> 껐는데, esbuild 는 `url(@/assets/logo.png)` 를 `paths` 로 정상 해석한다(실측). 배제하면
> `"@/*": ["src/*"]` 같은 가장 흔한 prefix 매핑이 URL 참조에서만 깨져 자산 404 가 되고,
> IIFE 포맷에선 `new URL("@/w.ts", "")` 가 TypeError 로 번들 전체를 죽인다.

> ⚠️ **지정자를 재작성하는 방식으로 구현하면 안 된다.** #4604 의 1차 시도는 `"./" ++ spec` 을
> 만들어 resolve 를 한 번 더 돌렸는데, 그러면 alias·`--fallback`·패키지 `browser` 필드·external
> 패턴·캐시 키가 전부 **다른 철자**를 보게 돼 각각 어긋났다. 철자는 그대로 두고 **탐색 순서만**
> 바꾼다.

> #4485 는 패키지가 형제보다 앞이었다. 형제가 패키지를 가리는 것을 회귀로 봤기 때문인데,
> 그 전제가 참조 번들러와 어긋나 있었다. 부작용으로 catch-all `paths` 매핑이 bare url() 을
> 가로채, 형제가 있는데도 `url(logo.png)` 와 `url(./logo.png)` 가 **서로 다른 파일**로 갈렸다.

- 형제 우선 대상은 bare 뿐 — `./`·`../`·`/abs`·scheme(`https:`/`data:`/`blob:`)·protocol-relative
  는 제외한다 (`isBareUrlRelativeSpecifier`). `?query`/`#fragment` 는 css_scanner 가 미리 suffix 로
  떼어내므로 bare + suffix(`url(f.eot?#iefix)`) 도 정상 재작성된다.
- `record.specifier` 는 **원문 그대로다** — css_emitter 가 원문 span 구간을 치환하고 bundler 의
  worker_map 키도 소스 원문이라, 스캔 시점에 고치면 lookup 이 어긋나 다시 원문 emit(= 404)이 된다.
- **정확히 그 이름의 파일일 때만** 이긴다. 일반 경로 해석 사다리(`tryResolvePathLike`)를 태우면
  확장자 붙이기·`.js`→`.ts` 매핑·RN `@2x` variant·디렉토리 인덱스까지 걸려, 동명 형제가 없는데도
  패키지·paths 대상이 조용히 가려진다. URL 은 실제 파일명을 그대로 쓰므로 확장자 추론이 애초에
  URL 의미론에 없다.
- `--alias` 대상이 없으면 **그대로 실패**한다. 원문 철자의 형제로 폴백해 봤지만 되돌렸다 —
  alias 대상이 단지 그 subpath 만 없는 경우까지 터져서, 사용자가 의도한 패키지 대신 무관한 앱
  로컬 파일이 조용히 번들됐다. 실패는 warning 으로 눈에 보이지만 잘못된 파일은 안 보인다.
- 패키지 `browser` 필드가 remap 한 지정자는 형제 우선을 **끈다**. remap 된 철자는 사용자가 쓴 적
  없는 이름이고, `--alias` 와 마찬가지로 명시적 재작성이라 동명 형제로 뒤집히면 안 된다.
- `--fallback:K=false` 로 끈 지정자도 형제 우선을 끈다. 형제가 있으면 정상 해석이 되어
  `applyFallback` 에 도달하지 못해, 라이선스·용량 때문에 일부러 뺀 자산이 그대로 방출된다.
- **디렉토리는 대상이 될 수 없다.** URL 은 파일을 가리키는 참조라 디렉토리 인덱스로 해석되면
  안 된다. 그런데 `DirEntryCache` 는 readdir 만으로 symlink 대상을 알 수 없어 files·dirs 양쪽에
  등록하므로, 디렉토리 symlink 가 `fileExists` 에 걸려 파일로 넘어가고 읽기 단계에서
  `ZNTC0200` 으로 **빌드 전체가 죽는다**. 그래서 `.css_url`/`.worker` 는 `Resolver.url_kind` 로
  디렉토리 후보를 거부한다.
  - ⚠️ 이 판정은 **kind** 에 걸어야 한다. bare 철자 경로(`trySiblingExact`)에만 넣으면
    `url(logo.png)` 는 살고 `url(./logo.png)` 는 죽는다 (#4612 리뷰 실측).
  - ⚠️ `dirExists` 만으로 자르면 **파일 symlink 까지 죽는다**(양쪽 등록). dir 로도 등록된
    후보만 `statFile` 로 확정한다.
  - ⚠️ stat 실패는 디렉토리가 **아닌** 것으로 친다. 후보를 버리면 깨진 symlink 나 일시적
    EMFILE 이 조용히 "동명 패키지로 폴백" 이 되어, 파일 이름을 짚어 주던 `ZNTC0200` 이
    사라지고 전혀 다른 자산이 실린다.
- `block_list` 에 걸리는 형제 후보는 없는 것으로 친다. 그냥 돌려주면 상위 `resolve()` 가 차단 후
  `ModuleNotFound` 로 끝내 버려, 원래 이기던 paths·node_modules 대상에 도달하지 못한다.
- `--fallback` 대상을 재해석할 때는 `url_relative` 를 **끈다**. 대상은 사용자가 옵션에 쓴 평범한
  모듈 지정자지 URL 상대 참조가 아니다 — 켠 채로 재진입하면 대상이 동명 형제에 가려진다.
- `--fallback:K=V`(재작성 형태)는 **형제가 없을 때만** 걸린다. `--fallback` 이 "정상 해석 실패
  시" 계약이고 형제는 정상 해석이므로 일관된 동작이다. NODE_PATH 와 symlink-sibling 복구도 같다.
- CSS `@import` 도 같은 순서다 (#4611). 전용 kind `.css_import` 를 써서 편입했다.
  ⚠️ JS 의 `import 'normalize.css'`(`.side_effect`)는 **들어오면 안 된다** — 진짜 패키지
  지정자라 앱 로컬 동명 파일에 가려지면 안 된다. 그래서 kind 를 나눴다. 나머지 동작(평가
  순서·tree-shaking·external 그룹핑)은 `.side_effect` 와 같다.
- `--packages=external` 의 "bare = npm 패키지" 자동 규칙은 `.css_url` 에 **그대로 적용된다**
  (#4485 알려진 한계, worker 는 #4483 이 제외). #4604 에서 빼 봤더니 의존성을 미해석 상태로
  두려는 라이브러리 빌드가 의존성 자산 **사본**을 dist 에 싣게 돼 되돌렸다.
- watch에서 `url(logo.png)`와 `url(./logo.png)`는 처음에 해당 파일이 없어도
  스타일시트 옆의 정확한 후보 경로를 감시한다. 생성·삭제·복원 시 증분 세션이
  해석 캐시와 그래프를 함께 갱신해 CSS와 자산을 다시 출력한다. 일반 JS import에서
  존재하지 않는 모든 확장자 조합을 감시하는 기능은 제공하지 않는다.

### 기본 asset 로더 + inline limit

`Loader.fromExtension` 이 폰트/이미지/미디어 확장자에 기본 `.file` 을 준다 (전엔 전부 `.none` →
`No loader is configured` 에러). 목록은 Vite `KNOWN_ASSET_TYPES` 와 동일 집합이며 확장자 비교는
대소문자 무시. 목록 밖 확장자는 여전히 `--loader:.ext=type` 명시가 필요하다.

`--asset-inline-limit=<bytes>` (기본 4096, `0`=끔) 이하 자산은 별도 파일 대신 data URL 로
인라인한다. 세 가지를 존중한다:

- `--loader:.png=file` 처럼 **명시** 지정된 로더는 인라인하지 않는다 (`ParsedLoader.explicit`).
  명시 요청이 암묵 기본값을 항상 이긴다.
- `.copy` 는 "원본을 그대로 복사" 라는 명시적 의도라 인라인 대상이 아니다.
- RN `asset_registry` 모드는 **절대** 인라인하지 않는다. Metro AssetRegistry 는 파일 경로 +
  `@2x`/`@3x` scale variant 를 전제로 동작하므로 data URL 로 바꾸면 네이티브가 자산을 못 찾는다.

## Vite 식 query-suffix import (#4467)

`import txt from "./a.txt?raw"` 처럼 specifier 뒤에 붙는 query 로 **import 단위** 로딩 방식을
고르는 관용구. Vite 생태계 문서·레시피가 널리 쓰는데 zntc 가 resolve 하지 못해
`ZNTC0100 Cannot resolve module` 이 났다 (monaco 의 워커 셋업이 `?worker` 를 쓴다).

```
"./icon.png?url"
        ↓  (resolver: 파일시스템을 치기 전에 알려진 query 를 뗀다)
"./icon.png"  → 일반 resolve (node_modules / extensions / tsconfig paths)
        ↓  (resolve 된 절대경로에 query 를 다시 붙인다)
"/abs/icon.png?url"   ← 모듈 경로 = dedup 키
        ↓  (loaders: query → 로더 강제, loader_explicit 로 마킹)
asset Module (loader = .file, inline-limit 무시)
```

- **query 를 경로에 유지하는 이유**: 같은 파일도 query 마다 **다른 모듈**이어야 한다
  (`x.png` 는 자산, `x.png?raw` 는 문자열). 모듈 경로가 dedup 키라, query 를 떼버리면 둘이
  한 모듈로 합쳐진다.
- **로더 매핑**: `?raw` → `.text`, `?url` → `.file`, `?inline` → `.dataurl`. 셋 다
  `loader_explicit` 로 마킹해 `--asset-inline-limit` 이 덮어쓰지 못하게 한다 — 사용자가
  URL 을 명시 요청했는데 data URL 이 나오면 요청과 어긋난다 (위 "기본 asset 로더 + inline
  limit" 의 "명시 요청이 암묵 기본값을 이긴다" 규칙과 같은 원리).
- **`?worker` / `?sharedworker`**: 새 인프라를 만들지 않고 **표준 worker 패턴을 합성**해
  기존 worker 기계를 그대로 재사용한다. 합성 소스가 `new Worker(new URL(...))` 표준 패턴이라
  import_scanner 가 worker record 로 잡고, 별도 청크로 빌드된 뒤 URL 이 최종 파일명으로
  재작성된다.

  ```js
  export default function WorkerWrapper(options) {
    return new Worker(new URL('./x.worker.js', import.meta.url), options);
  }
  ```

  브라우저용 ESM은 `import.meta.url`을 유지한다. 클래식 스크립트는 각 출력 파일을
  실행할 때 `document.currentScript.src`를 저장해 두고, 이벤트 처리 중에 Worker를
  만들어도 같은 주소를 기준으로 경로를 계산한다. 현재 스크립트 주소가 없으면
  `document.baseURI`를 쓰고, 문서가 없는 중첩 Worker에서는 `location.href`를 쓴다.
  릴리스 빌드의 `import.meta.url`도 같은 주소다. CommonJS와 UMD를 Node에서 불러오면 출력 파일의 주소다.
  브라우저용 dev 번들과 HMR 갱신 코드는 `import.meta.url`도 이 주소로 읽는다. ES 모듈 번들이면 번들 자신의
  주소다. `import.meta.url`이 없던 ES 모듈 번들에 갱신으로 처음 생기면 페이지를 다시 읽는다. `const { url } = import.meta`처럼 객체로
  써도 같다. 청크로 나눈 IIFE 출력의 갱신은 모듈이 들어 있던 청크의 주소를 읽는다. React Native에는 스크립트 주소가 없어 dev와 release 모두 빈 문자열이다.

- **`with { type }`** 은 해석이 끝난 경로에 `?with=<type>` 을 붙여 같은 방식으로 처리한다. 그 파일을
  원래 같은 로더로 읽는다면 붙이지 않는다. 플러그인에는 query 를 뗀 경로와 `with` 를 넘긴다.
- **`new URL(f, import.meta.url)`** 은 `.asset_url` import record 가 된다. 파일은 `?url` 모듈로
  그래프에 들어가지만 실행할 JS가 아니므로 의존성으로 연결하지 않는다. 방출한 이름은 Worker와 같은
  표(`worker_map_per_module`)로 codegen 에 전달돼, 청크 폴더와 클래식 스크립트의 기준 주소도 Worker와
  똑같이 처리된다.

- **`Module.diskPath()`**: `path` 는 query 를 유지하므로 파일 열기 / basename / 확장자 계산에는
  query 를 뗀 경로를 써야 한다. 이걸 빼먹으면 `icon.png?url` 의 확장자가 `.png?url` 이 된다.
- **알려지지 않은 query 는 건드리지 않는다** — `?vue&type=style&lang.css` 는 플러그인이 가상
  경로로 처리하는 기존 관용구라 그대로 흘려보낸다. 알려진 토큰(`raw`/`url`/`inline`/`worker`/
  `sharedworker`)만 해석하며, `?worker&inline` 처럼 조합되면 **worker 가 이긴다** (Vite 동일).

## ESM 실행 순서 보장

- 스코프 호이스팅 시 원본 ESM의 top-level 코드 실행 순서가 바뀌면 안 됨
- 예: `import './a'; import './b';` → a.js의 사이드이펙트가 b.js보다 먼저 실행 보장
- 순환 참조 + 사이드이펙트 + 스코프 호이스팅이 충돌하는 복잡한 문제
- **모듈 그래프 설계 단계에서 잡아야 함** — 나중에 끼워넣기 어려움
- Rollup 참고: `rollup/src/utils/executionOrder.ts` (~100줄, DFS 후위 순서)
- Rolldown 참고: `rolldown/crates/rolldown/src/chunk_graph/`

## 모듈 그래프 설계 (Rollup 코드 분석 기반)

- Rollup의 `analyseModuleExecution`: DFS 후위 순서로 execIndex 부여
  - 정적 dependencies 재귀 방문
  - 순환 참조 → cyclePaths 기록 (에러 아닌 경고)
  - 동적 import → 별도 Set, 정적 의존성 처리 후 방문
  - top-level await 있는 동적 import → 정적 의존성으로 승격
- Rollup 자체도 "현재 알고리즘이 불완전" 인정 (주석에 명시)

**Module에 필요한 정보 (Rollup 분석 결과):**

```zig
const Module = struct {
    path: []const u8,
    ast: ?Ast,                     // 파싱된 AST (파싱 전에는 null)
    dependencies: []ModuleIndex,   // 정적 import (순서 보장 — 배열)
    dynamic_imports: []ModuleIndex,// 동적 import (별도 관리)
    implicit_before: []ModuleIndex,// 암시적 로딩 순서
    exports: ExportMap,            // export 이름 → 심볼
    side_effects: bool,            // tree-shaking 판단
    exec_index: u32,               // DFS 후위 순서 = 실행 순서
    cycle_group: u32,              // 순환 참조 그룹 ID
    uses_top_level_await: bool,    // 동적→정적 승격 판단
    state: enum { reserved, parsing, ready },
};
```

**병렬 파싱 + 순서 보장 전략 (Rolldown 방식):**

1. 진입점 파싱 → import 발견 → 그래프에 슬롯 예약 (import 순서대로)
2. 예약된 모듈을 병렬 파싱 (파일별 Arena, 멀티스레드)
3. 파싱 완료 → 예약 슬롯에 AST 채움 → 새로운 import 발견 → 다시 슬롯 예약
4. 모든 파싱 완료 후 DFS 후위 순서로 exec_index 부여 (싱글스레드)
5. 슬롯 예약 순서가 import 순서를 보장 → exec_index가 ESM 실행 순서 보장

## Tree-shaking 전략

- ✅ **1단계**: export 사용 추적 — 모듈 수준 tree-shaking (미사용 모듈 제거, fixpoint 분석)
- ✅ **2단계**: `@__PURE__` / `@__NO_SIDE_EFFECTS__` 활용 — 렉서 감지 → semantic/cross-module 전파 → 순수 호출 판별.
  `@__NO_SIDE_EFFECTS__` 는 함수 선언, 함수 식, 화살표 함수에 쓴다. `const` 앞에 적으면 첫 번째 변수의
  함수에 적용된다. 다른 모듈에서 부른 결과를 쓰지 않으면, 인자에 부작용이 없는 호출을 함께 지운다
- ✅ **2.1단계**: 사용자 pure hint — `--pure:callee` / `BuildOptions.pure`를 기존 pure flag로 반영
- ✅ **2.5단계**: sideEffects 지원 — package.json `sideEffects: false` + 자동 순수 판별
- ✅ **2.5b**: sideEffects 글롭 패턴 — `sideEffects: ["*.css"]` 배열 형태 (matchGlob 기반)
- ✅ **statement-level**: rolldown 방식 symbol graph + BFS 도달성 (`stmt_info.zig` / `statement_shaker.zig`)
- ⬜ **3단계**: 깊은 사이드 이펙트 분석 — getter/proxy/global 변수 판단 (후순위)
- ZNTC 유리점: semantic analyzer의 스코프/심볼이 이미 있고, `@__PURE__` 렉서 지원, 인덱스 기반 AST로 노드 제거가 태그 변경만으로 가능

## Tree-shaking 구현 (모듈 수준 + statement 수준)

번들러의 트리쉐이킹은 두 패스로 나뉜다. **모듈 수준** 은 어떤 모듈/export 가 도달 가능한지를 fixpoint 로 좁히고, **statement 수준** 은 모듈 안에서 어떤 top-level 문이 살아남는지를 symbol graph BFS 로 결정한다. 별도로 트랜스파일-only 경로 (번들러 미사용) 에는 `BindingLite` 라는 fast-path 가 named import elision 만 좁게 수행한다.

```
src/bundler/
  tree_shaker.zig          ← 모듈 수준 fixpoint, used_exports, has_direct_used_export
  stmt_info.zig            ← statement 단위 symbol graph (declared/referenced)
  statement_shaker.zig     ← StmtInfo + reachable bitset → skip_nodes 계산
  binding_scanner.zig      ← import_specifier → BindingRecord 추출 (SPEC_FLAG_TYPE_ONLY skip)
  purity.zig               ← @__PURE__, builtin pure ctor, sideEffects 자동 판별

src/transformer/transformer.zig
  shouldElideImportSpecifier  ← named specifier 단위 elision (verbatim 가드)
  namedImportValueUse          ← BindingLite 결과 조회

src/transpile.zig
  hasNamedImportLocalBindingShadow / collectBindingLite ← 트랜스파일 fast-path
```

### 1단계 — 모듈 수준 (`tree_shaker.zig`)

진입점부터 fixpoint 반복으로 도달 가능한 모듈/export 를 좁힌다 (`max_fixpoint_iterations = 100`, 실측 2-3회 수렴). 핵심 자료구조:

| 필드                                                     | 의미                                                                                                |
| -------------------------------------------------------- | --------------------------------------------------------------------------------------------------- |
| `used_exports: HashMap("module_idx:export_name" → bool)` | export 단위 사용 여부 (`ALL_EXPORTS_SENTINEL = "*"` 로 entry/dynamic-import 모듈 마킹)              |
| `has_direct_used_export: []bool`                         | 모듈 단위 used export 유무 — `hasAnyUsedExport` 가 O(1) (#917)                                      |
| `re_export_star_targets: ?DynamicBitSet`                 | `export * from` source 모듈 마스크 — fixpoint 안 `tryMarkReExportNsSubset` O(M·E) 스캔 회피 (#1928) |
| `module_stmt_infos: []ModuleStmtInfos`                   | 모듈별 StmtInfo (fixpoint **이전** 에 일괄 구축, BFS 진입 시 O(1) 조회 #1558)                       |

알고리즘:

1. 진입점 + dynamic import target → `used_exports[*]` seed (#1260: dynamic import 는 정적 분석 밖이라 entry 취급)
2. 포함 모듈의 import specifier 스캔 → `(source_module, imported_name)` 키로 마킹
3. re-export chain 따라 cascade — `buildSymToIbMaps()` 가 fixpoint 각 iteration 마다 lazy 갱신해 같은 iteration 내 `followImport` 가 정상 동작
4. 모듈 inclusion: `!has_used_export && !is_entry && !has_evaluation_side_effects` → 제거 (bitset)

성능 기록:

- fixpoint oscillation 수정 (#1558): 100회 → 2회 — 미사용 모듈 제거를 fixpoint **밖** 으로 분리
- StmtInfo 사전 구축 (#1558 / #920): tree-shake 29.8 → 5.6ms (-81%), 전체 transpile 82.7 → 56.9ms (-31%)

### 2단계 — Statement 수준 (`stmt_info.zig` + `statement_shaker.zig`)

semantic analyzer 가 만든 `symbol_ids` (node_index → symbol_index) 를 재활용해 top-level statement 단위 symbol graph 를 구축한다.

```zig
// stmt_info.zig
pub const StmtInfo = struct {
    node_idx: u32,
    span: Span,
    has_side_effects: bool,
    declared_symbols: []const u32,    // 이 stmt 가 선언하는 top-level 심볼
    referenced_symbols: []const u32,  // 참조 (declared 제외)
};

pub const ModuleStmtInfos = struct {
    stmts: []StmtInfo,
    cjs_export_facts: []const CjsExportFact,        // exports.foo = ... 정적 증명
    symbol_to_stmt: []const ?u32,                    // symbol → 선언 stmt (O(1))
    sym_to_referencing_stmts: []const []const u32,   // symbol → 참조 stmt 들
    sym_to_writer_stmts: []const []const u32,        // 비선언 write (`var _a; _a = AST;` TS 패턴)
    sym_to_side_effect_stmts: []const []const u32,   // side-effectful 참조
    ...
};
```

도달성 BFS (`computeReachable`):

- **Seed**: side-effectful stmt + used export 의 선언 stmt + writer stmt
- **전파**: `referenced_symbols` 재귀, `symbol_to_stmt`/`sym_to_writer_stmts` 로 의존 stmt enqueue
- **출력**: stmt 도달성 bitset → emitter 가 skip_nodes 로 변환

`statement_shaker.zig` 는 transformer 의 `newSymbolIds` (linker rename 후) 를 받아 도달성을 재계산해 스코프 호이스팅과 정합성을 맞춘다 (#1558 Phase 4).

### 순수성 분석 (`purity.zig`)

재귀 깊이 128 제한. 무엇이 평가되는지로 판단한다. `make().x` 는 `make()` 를 부르므로 순수하지 않다.

- **순수**: literal, identifier, `this`, function/arrow expression
- **객체/배열/템플릿/콤마**: 원소 모두 순수 (computed key 도 key+value 둘 다). 배열 spread 는 iterator 를 돌리므로 배열·문자열 리터럴만
- **멤버 읽기**(객체 spread 포함): 객체와 computed key 가 순수하면 순수. getter 는 무시한다. esbuild · Rolldown · Rspack 은 쓰지 않는 `x.y` 도 남긴다
- **타입 표기**: `as`, `satisfies`, `!`, Flow cast 는 안쪽 표현식과 같다
- **낮춘 모양**: ES5 로 낮춘 템플릿(`"a".concat(b)`)과 computed key 객체(`(_a = {}, __publicField(_a, key, value), _a)`)는 원래 모양과 같다
- **`@__PURE__` 호출**: 인자가 순수하면 순수. 표시는 호출에 대한 것이고, 인자는 그 전에 평가된다
- **Builtin pure constructor** (unresolved global 컨텍스트만):
  - `Set/Map/WeakSet/WeakMap`: `new` 전용, 인자는 무인자/null/undefined/ArrayExpression 만 (iterator protocol side-effect 회피)
  - `Array/Date/String`: 인자 재귀 pure 검사
  - `Error` 계열: msg 인자가 Symbol 아님 정적 증명 필요
  - `Object.freeze`/`Object.assign`: fresh literal 제약 special case
- **Statement 순수**: function/class declaration, pure variable initialization, side-effect-free export
- **`@__PURE__` 주석**: 바로 뒤에 오는 체인의 **마지막** call/new 에 `is_pure` 플래그를 단다(`/* @__PURE__ */ styled.div.withConfig({})(css)`). 호출이 괄호 안에 홀로 있어도 된다. ES5 클래스가 그렇다: `/* @__PURE__ */ (function () { … }())`. `(1, f())` 나 `(f()).x` 에는 붙지 않는다

모든 규칙은 `tests/integration/tests/unused-expressions.test.ts` 가 Node 로 실행해서 확인한다.
이미 실행되기로 정해진 코드를 지우는 패스(문 자리 DCE, dead store)는 더 엄격한 `isRemovableAtStmtPos` 를 쓴다.

`sideEffects` 필드:

- `false` → 그 파일 자신의 것(export 나 문장)이 필요할 때만 실행한다. 다른 파일의 export 를 넘겨주기만 하면 실행하지 않고, **그 파일이 import 하는 것도 실행하지 않는다**.
  `import { mean } from 'd3'` 는 `d3-transition`(`sideEffects: true`)을 가져오지 않는다. 파일 자신의 선언도 아무도 쓰지 않으면 남지 않는다. 호출이나 대입뿐인 문장(`config(en());`)은 이름이 그 파일을 지나가면 실행한다(DECISIONS.md D114). 이름공간 객체 · `import()` · `require()` 는 파일 전체를 쓴다. `preserveModules` 에서는 모든 파일이 남는다
- `["*.css"]` → glob 매칭 (단조 적용, 예외 없음, INVARIANTS.md § sideEffects 참고)
- 적용 범위: 모듈에서 **가장 가까운** package.json. node_modules 패키지뿐 아니라 프로젝트·워크스페이스 패키지 코드에도 적용된다 (esbuild/rolldown/webpack 동일, #5634)
- 자동 순수 판별: entry 가 아닌 모듈의 top-level 이 모두 순수면 `side_effects = false` 자동 설정. 단 평가 효과가 있는 모듈을 정적으로 import 하면 순수가 아니다 — import 자체가 그 모듈을 평가한다 (#5638)

### Type-only import elision

두 진입점이 협력한다.

**번들러 경로** (`binding_scanner.zig` + `transformer.zig`):

1. `extractImportBindings`: `import_specifier.binary.flags & SPEC_FLAG_TYPE_ONLY != 0` 인 specifier 는 BindingRecord 미생성 — 런타임 바인딩 자체가 없으므로 자연 elide
2. `shouldElideImportSpecifier` (transformer.zig:4833): `verbatim_module_syntax = false` 가드 + named specifier 한정. symbol table 의 `reference_count` 와 `isValueUse()` 로 "값 위치 참조 0" 인 named import 만 제거 (#1791 Phase D)

`import { type A } from './t'` 처럼 이름이 모두 타입인 import 는 통째로 빠지고 그 모듈은 로드되지 않는다. TypeScript 는
`verbatimModuleSyntax` 이면 남기고, Flow 는 언제나 뺀다. 이 판정은 한 곳(`parse_module.zig` 의 `elideImportsOfTypes`)에서만 한다.
파서로 읽은 파일과 디스크 캐시에서 읽은 파일이 같은 답을 얻어야 한다.

default/namespace specifier 는 JSX pragma, CSS-in-JS implicit-use 위험으로 elision 미지원 (#1793 revert 사유).

**트랜스파일 fast-path** (`transpile.zig` BindingLite):

- 번들러가 아닌 단일 파일 트랜스파일 모드에서 full semantic 없이 named import 제거를 노리는 경량 스코프 분석
- `collectBindingLite` 가 named import local 을 수집, `markBindingLiteValueUses` 가 program 트리를 한 번 훑어 value-use 마킹
- value-use 가 0 인 local 은 transformer 의 `namedImportValueUse(local_name)` 조회로 제거됨
- BindingLite 는 scope 를 완전히 모델링하지 않아, **import local 과 같은 이름의 binding 이 다른 곳에서 다시 선언되면** 보수적으로 full semantic 경로로 fallback (`hasNamedImportLocalBindingShadow`, PR #2410)

### CJS export facts (`stmt_info.zig`)

CJS module 도 일부는 정적으로 export 를 증명할 수 있어 트리쉐이킹 가능하다.

```zig
pub const CjsExportFact = struct {
    pub const Kind = enum {
        assignment,             // exports.foo = rhs
        object_property,        // module.exports = { foo: rhs, ... }
        define_property_value,  // Object.defineProperty(exports, 'foo', { value: rhs })
        define_property_getter, // ... { get: () => rhs }
    };
    export_name: []u8,
    statement_index: u32,
    rhs_symbol: ?u32,
    kind: Kind,
    is_safe_to_prune: bool,
    ...
};
```

증명 가능한 패턴만 fact 로 등록되고, dynamic property (`exports[k]`) / runtime branch (`if (cond) exports.foo = ...`) / getter side-effect 는 제외돼 보수적으로 보존된다.

### Runtime helper

변환이 부르는 helper(`__classCallCheck`, `__async` 등)는 살아 있는 문장이 부를 때만 남는다. Bundler 가 직접 이름을 쓰는 helper(`__esm`, `__toESM`, `__export` 등)는 AST 에 읽는 곳이 없으므로 import 가 있으면 남긴다. 구분은 `runtime_helper_modules.zig` 의 `only_called_in_tree` 이다.

### `this` 로 넘어가는 이름공간 (`export_reads_this.zig`)

`ns.f()` 는 이름공간을 `f` 의 `this` 로 넘긴다. `f` 가 자기 본문(매개변수 기본값과 안쪽 화살표 함수 포함)에서 `this` 나 직접 `eval` 을 쓰면 호출을 `f()` 로 줄이지 않고 이름공간 객체에서 부르며, 그 파일의 모든 이름을 읽힌 것으로 센다. CommonJS 의 기본값 `x.f()` 도 같다. 다른 호출이 돌려준 함수(`const f = make()`)와 다시 대입되는 변수는 세지 않고 `f()` 로 부른다. ramda · lodash 의 함수가 모두 그런 모양이라, 세면 `import * as R` 하나로 패키지 전체가 남는다.

ES5 로 낮춘 `ns.f(...args)`(`ns.f.apply(ns, args)`)와 ES2019 이하의 `ns.f?.()` 도 같은 기준이다. `this` 를 쓰는 함수가 아니면 `ns` 대신 `void 0` 을 넘긴다 (`namespace_receivers.zig`).

### 이름공간 안의 이름공간 (`namespace_path.zig`)

`import * as z` 의 `z.inner.used()` 는 `inner` 를 이름공간으로 내보내는 파일이 있으면 `used` 하나를 읽은 것으로 센다. `inner` 의 객체는 만들지 않고, `used` 의 변수를 바로 쓴다. 이름은 `resolveExportChain` 이 푼다. `inner` 자체를 값으로 쓰거나(`Object.keys(z.inner)`, `z.inner[name]`), 없는 이름을 읽거나, `this` 를 읽는 함수를 부르면 객체가 필요하다.

파일이 문장 하나도 출력하지 않으면(`writesNothing`) 그 파일이 넘기기만 하는 이름공간의 객체도 만들지 않는다. `import * as z from './x'; export default z` 의 기본값은 이름공간 자체의 다른 이름이다(`default_export_alias.zig`).

### 한계

- **Namespace import barrel**: `import * as X; export { X }` / `re_export_namespace` 처리 완료 (`requested_exports.zig` + `linker.zig:1237` + `tree_shaker.zig:1220`). 남은 정밀화는 **wrapper-barrel body mutation** — lodash-es `lodash.default.js` 처럼 imported binding 을 mutate 하는 패턴은 `isWrapperBarrel` 가 lazy 통째 비활성화 (보수적). default import 의 부분 method 사용 시에도 모든 mutation 이 link 됨.
- **getter/proxy/global side-effect**: 깊은 분석 미구현 (전략 3단계, 후순위).
- **BindingLite shadow 한계**: 64 개 초과 named import 는 full semantic 으로 보수적 fallback (스택 버퍼 overflow — `transpile.zig` `hasNamedImportLocalBindingShadow`).

## 스코프 호이스팅 deconflict 개선 (TODO — 구조적 수정 필요)

현재: well-known global 이름 목록(`isReservedName`)을 상수로 관리. 모듈의 top-level 변수가 글로벌을 shadowing하면 리네임.

- **문제**: 목록이 환경마다 다르고 (브라우저 vs Node.js), 수동 관리 필요. 누락 시 TDZ 버그.
- **목표**: Rolldown 방식 — `root_unresolved_references()` (실제 사용된 글로벌)를 자동 수집하여 예약. 상수 목록 불필요.
  - esbuild: `SymbolUnbound` (미해석 참조 = 글로벌)를 자동 예약 + 모듈 래핑으로 TDZ 방지
  - Rolldown: 2-phase renaming — root scope 글로벌 예약 → nested scope 캡처 방지 리네임
  - 참고: `references/rolldown/crates/rolldown/src/utils/renamer.rs`, `references/rolldown/crates/rolldown/src/utils/chunk/deconflict_chunk_symbols.rs`
  - 참고: `references/esbuild/internal/renamer/renamer.go` (ComputeReservedNames)
- **구현 시점**: semantic analyzer의 스코프/심볼 데이터가 이미 있으므로, 번들러 안정화 후 진행

## Code splitting 전략

- 동적 import (`import('./page')`) 기준 청크 분할
- 공통 모듈 추출: 여러 진입점이 공유하는 모듈 → 별도 청크
- 작은 common 청크 자동 병합: `minChunkSize` (Rollup `experimentalMinChunkSize` 류).
  `src.bits ⊆ dst.bits`(over-fetch 없음)인 경우만 병합, entry/manual/dynamic 보존
- CSS 청크: JS 청크별 CSS 분리, CSS→CSS `@import` 는 쓰는 청크마다 인라인. ESM 출력에서 시트를 불러오는 쪽은
  셋이다 ([D110](./DECISIONS.md)):
  - `zntc build`의 HTML은 진입점이 정적으로 쓰는 시트만 실행 순서대로 건다.
  - `import()`는 대상 페이지와 그 공용 청크의 시트를 스크립트와 함께 받고, 모두 온 뒤에 끝난다.
  - `zntc bundle`의 진입점은 HTML에 빠진 시트를 스스로 넣는다(HTML을 직접 쓰는 경우). `zntc build`의 진입점에는 그런
    코드가 없다.

  문서에 있는 시트는 다시 넣지 않고, 없는 시트는 다음에 올 시트 앞에 넣는다. 주소는 JS 청크와 같은 규칙이라
  `cssNames`가 `entryNames`와 다른 폴더여도 맞는다. 다른 포맷(IIFE 등)은 청크가 자기 시트를 `<link>`로 넣고
  기다리지 않는다.
- 이름공간 객체(`import * as ns` 를 값으로 쓸 때의 `ns`): 모듈이 있는 청크에 하나만 만들고, 쓰는 청크가
  import 한다. 이름공간 안의 이름공간(`export * as`)도 같다. 어느 청크가 어느 객체를 읽는지는 출력을 쓰기
  전에 정한다(`chunk.zig` 의 `shareNamespaceObjects`). **알려진 한계**: 다음 두 경우에는 객체가 여러 개라서
  이름과 값은 같아도 `===` 는 거짓일 수 있다.
  - 모듈이 엔트리이거나 `import()` 로도 열리는 경우. 그 청크의 export 는 밖에서 그대로 보이므로 객체를 더
    내보내면 `import()` 의 결과에 없던 이름이 생긴다. 그래서 읽는 청크마다 하나씩 만든다.
  - `--preserve-modules --format=cjs`. 다른 파일에서 받는 것은 `exports` 이고, 이름이 정렬되어 있지 않고
    default 만 있는 파일에서는 그 값 자체이다. 그래서 `import * as` 를 값으로 쓰는 파일마다 하나씩 만든다.

### Naming 옵션 default (esbuild parity)

`entryNames` / `cssNames` 의 default 는 `[dir]/[name]` (PR B-4b sub-2 부터,
semver-major). entry source path 의 `entry_dir` (모든 entry 의 longest
common parent — esbuild `outbase` 동치) 기준 relative dir 이 path 에 prefix.

| 패턴 토큰 | 의미                                                                     |
| --------- | ------------------------------------------------------------------------ |
| `[name]`  | entry 모듈의 basename (확장자 제거)                                      |
| `[hash]`  | content hash (8자리 hex). 명시한 패턴에만 부여                           |
| `[dir]`   | entry-relative dir. 빈 dir 시 토큰 + 인접 `/` 함께 skip (esbuild parity) |

옛 default `[name]` 평면 동작이 필요하면 명시적 opt-out:

```js
// zntc.config.ts
export default { entryNames: '[name]', cssNames: '[name]' };
```

`chunkNames` (`[name]-[hash]`) / `assetNames` (`[name]-[hash]`) 는 dir 정보
없는 청크 (manualChunks / common / asset) 에 적용되어 미변경. manualChunks
청크는 `chunk.kind == .entry_point` 가 아니므로 entry_names 가 적용되지
않는다 (PR B-4b sub-3 fix).

- 순환 참조: 같은 청크로 묶기. 순환하는 모듈은 늘 같은 엔트리에서 도달하므로 공통 청크에 함께 있다.
  `import()` 로 여는 모듈은 자기 청크를 갖지만, 공통 청크의 모듈과 순환하면 공통 청크에 남고 `import()` 는
  거기서 이름공간을 읽는다(`chunk.zig` 의 `staysInSharedChunk`). 나누면 두 청크가 서로를 부른다. 그러면 파일이
  원래와 다른 순서로 실행되고, ES 모듈이 아닌 출력에서는 먼저 불린 쪽이 상대의 빈 `exports` 를 읽는다.
  **알려진 한계**: 엔트리 자신이 순환에 있고 다른 엔트리도 그 모듈에 도달하면 청크가 여전히 서로를 부른다.
  엔트리의 코드가 아직 자기 파일을 떠날 수 없기 때문이다.
- 런타임 로더: 청크를 동적 로드하는 코드 생성 (ESM 기반)

### 동적 import specifier 정책 (literal-only)

**지원**: `import("./page.js")` 처럼 **빌드할 때 정해지는 문자열** specifier 만 정적 분석되어
청크 경계로 인식·분할된다. 상수를 `+` 로 이은 것(`import("./a" + ".js")`)과 값이 없는 템플릿(``import(`./a.js`)``)도
그렇다. 파서가 문자열 하나로 바꾸므로(`foldConstantPath`) `require()` 도 같고, 압축 여부와도 상관없다.

**한계**: 변수가 들어간 **비-리터럴 specifier**
(`import(name)`, ``import(`./m-${n}.js`)``, `import("./a"+b)`) 는 정적 분석
범위 밖이라 **코드 분할 대상이 아니다**. 해당 호출은 변형 없이 네이티브 런타임
`import()` 로 그대로 남아 브라우저/런타임이 처리한다(번들에 미수집·미인라인,
별도 진단 없음).

**원리**: 어떤 모듈이 로드될지 빌드 타임에 알 수 없으면 안전한 청크 그래프를
구성할 수 없다. 무분별한 디렉터리 통째 번들링(over-bundling)을 피하기 위한
의도된 제약이며 esbuild 와 동일한 경계다. 디렉터리 단위 동적 로딩이
필요하면 `require.context`(Metro/webpack 호환, 인자 전부 리터럴)를 쓴다.

## 테스트 전략 (TDD)

- **원칙**: 버그 하나 = 테스트 하나. 이슈 재현 테스트 먼저 → 수정 → 같은 버그 재발 방지
- **모듈별 유닛 테스트**: 파일시스템 없이 가짜 데이터로 격리 테스트
  - resolver ~50개, graph ~40개, linker ~30개, tree_shaker ~30개, emitter ~50개
- **픽스처 테스트**: `tests/bundler/fixtures/` — 입력 파일 → 기대 출력 비교
- **실행 비교 테스트 (핵심)**: 번들 결과를 실행해서 동작 확인 (출력 형태보다 실행 결과가 중요)
- **호환 테스트**: 같은 입력으로 Rollup과 실행 결과 비교 (Rolldown 방식)
- ✅ **스모크 테스트**: 111개 패키지 빌드+실행 검증 (CI 통합, tests/benchmark/smoke.ts)
- **도입 순서**: B1에서 유닛+픽스처 → B2에서 실행 비교+호환 → ✅ 프로덕션 전 스모크

## 실전 검증 로드맵

- **1단계 (지금 가능)**: 실제 .ts/.tsx 파일을 ZNTC로 변환, esbuild/SWC 출력과 비교
- **2단계 (Arena 후)**: `hyperfine`으로 대형 파일 벤치마크 (ZNTC vs esbuild vs SWC)
- **3단계 (N-API 후)**: `@zntc/vite-plugin`로 실제 React/Vue 프로젝트 개발 서버
- ✅ **4단계 (번들러 MVP)**: 실제 프로젝트 빌드 스모크 테스트 — 111/111 통과, CI 통합 완료

## 성능 저하 위험 포인트

| 기능                | 위험도   | 원인                                    | 대응                            |
| ------------------- | -------- | --------------------------------------- | ------------------------------- |
| 모듈 해석           | **높음** | 파일시스템 I/O 폭발 (node_modules 탐색) | 해석 결과 캐시, 병렬 I/O        |
| Tree-shaking (깊은) | **높음** | 전체 AST 재순회                         | 1단계는 export 추적만, 점진적   |
| Code splitting      | **높음** | 청크 분할이 NP-hard에 근접              | esbuild처럼 단순 자동 분리 먼저 |
| 스코프 호이스팅     | 중간     | 변수 충돌 해결에 심볼 테이블 필요       | semantic analyzer 재활용        |
| 모듈 그래프         | 중간     | 파싱 대기                               | 파싱과 동시 구축 (esbuild 방식) |

## 멀티스레드 모델

- **파일 파싱**: 파일별 독립 Arena → lock-free 병렬 파싱
- **모듈 그래프**: 싱글 스레드 (의존성 순서가 중요)
- **변환/코드젠**: 파일별 병렬
- Zig의 `std.Thread.Pool` + 파일별 Arena 독립으로 Rust 대비 lock contention 최소화 가능

## 파일 변경 감지 전략

- **현재**: OS 파일시스템 이벤트 (macOS kqueue, Linux inotify, Windows ReadDirectoryChangesW) — 구현 완료
- **추가 예정**:
  - 폴링 폴백: Docker 볼륨/NFS 등 OS 이벤트가 불안정한 환경 대응 (mtime 비교)
  - LSP 연동: 에디터 didSave/didChange 이벤트로 파일 저장 전에도 감지 가능
  - io_uring (Linux): inotify보다 시스템콜 오버헤드 적은 비동기 I/O (성능 최적화 시점)
- **증분 재빌드**: 파일 변경 → 모듈 그래프에서 영향받는 모듈만 재빌드 → HMR 전송

## React Native 지원 (Rolldown 방식 — Metro 레거시 불필요)

- **방향**: 표준 ESM 번들러(Rolldown 계열) 위에 RN 특화 기능을 플러그인/코어 옵션으로 얹는 접근. Metro의 런타임 규약을 그대로 들고 가지 않음.
- **불필요한 Metro 레거시** (구현하지 않음):
  - `__d` 래핑 — 표준 스코프 호이스팅으로 대체
  - Haste 모듈 시스템 — Node.js 표준 해석으로 대체
  - 의존성 맵 (숫자 ID) — 표준 import로 대체
  - RAM 번들 — code splitting으로 대체
- **필요한 RN 특화 기능**:
  - ~~`platformResolverPlugin`~~ — ✅ 코어 옵션으로 구현 (`--resolve-extensions`, `--main-fields`)
  - ~~`flowStripPlugin`~~ — ✅ ZNTC 코어에서 직접 구현 (`--flow`, flow.zig)
  - `preludePlugin` — polyfill/InitializeCore 주입 (플러그인으로)
  - `assetPlugin` — 이미지 등 에셋 처리 (플러그인으로)
  - ~~`hermesCompatPlugin`~~ — ✅ `--target=es5`로 대응
  - ~~`react-refresh`~~ — ✅ ZNTC dev server에 내장
  - ~~글로벌 주입~~ — ✅ `--define:__DEV__=true` 등
- **핵심 설정**: `strictExecutionOrder: true` (ESM 실행 순서 보장)
- **Hermes 바이트코드**: `.hbc` 출력 — Hermes 컴파일러와 C ABI 연동

## 외부 통합 (플러그인/라이브러리)

```
Zig 코어 (parser + transformer + codegen)
    │
    ├─ CLI (직접 사용) — ✅ 이미 구현
    ├─ C ABI (.so/.dylib) — Zig export fn으로 노출
    │   └─ N-API 네이티브 모듈 (npm 패키지, 최고 속도)
    │       ├─ @zntc/vite-plugin    (esbuild 자리 대체)
    │       ├─ zntc-loader         (swc-loader 자리 대체)
    │       └─ rollup-plugin-zntc
    └─ WASM (.wasm) — ✅ 빌드 이미 가능
        └─ @zntc/wasm (npm 패키지)
            ├─ 브라우저 playground / 온라인 REPL
            └─ Deno/Bun/Cloudflare Workers 호환
```

- **도입 시점**: Phase 6 초반에 C ABI 노출 → N-API 바인딩 → npm 패키지 → 플러그인 래퍼
- **핵심**: N-API 바인딩 하나만 만들면 Vite/Webpack/Rollup 플러그인은 JS 래퍼 수십 줄
- esbuild, SWC가 동일한 구조로 생태계 확장에 성공한 검증된 패턴

## WASM 빌드 사이즈 (#1885 / #1899)

WASM 모듈은 **transpile-only** 와 **bundler** 두 binary 로 분리해서 빌드한다 — bundler 는 graph/resolver/linker + wasi-libc (thread support) 가 포함되어 ~1.7배 크기.
playground 가 trans pile-only 모드에선 작은 binary 만 다운로드, bundler 모드 진입 시 lazy 로드 (`initBundler()`) — 두 함수가 별도 entry point 라 자연 lazy.

`zig build wasm wasm-bundler` (둘 다 `.optimize = .small`) 후 `bun scripts/measure-wasm-size.ts` 로 측정한 사이즈:

| Target              | Role           |       Raw | Gzip (-9) | Brotli (q=11) |
| ------------------- | -------------- | --------: | --------: | ------------: |
| `zntc.wasm`         | transpile-only | 908.5 KiB | 321.0 KiB |     250.0 KiB |
| `zntc-bundler.wasm` | bundler        |  1.57 MiB | 512.6 KiB |     393.7 KiB |

- 분리 결정: 단일 binary (1.57 MiB) 면 transpile-only playground 도 풀 bundler 다운로드 강제 → 분리 우위. 후속 wasm-opt (binaryen) 적용 시 추가 10-30% 절감 가능 (별도 follow-up).
- `playground/bundler` 페이지에서만 `initBundler()` 호출 → bundler binary 가 lazy 로드.
- 회귀 추적: `bun scripts/measure-wasm-size.ts` 를 빌드 후 실행. CI 통합은 후속 PR.
