# Usage

CLI 실행법, `@zntc/core` JS API, 그리고 주요 옵션의 동작 규칙을 한곳에 정리한 문서.

## Commands

```bash
zig build [test|test262|napi|wasm|run]
```

- NAPI 테스트: `cd packages/core && bun test` (또는 `node --test napi.test.mjs`)
- 통합 테스트: `cd tests/integration && bun test` (**반드시 이 디렉토리에서 실행** — 루트에서 실행 시 경로 해석 실패)
- 스모크 테스트: `cd tests/benchmark && bun run smoke.ts` (실제 npm 패키지 빌드/실행 검증)
- 전체 CLI 옵션: `zntc --help`

### 라이브러리 번들 (`zntc bundle`)

```bash
zntc bundle src/index.ts -o dist/index.js --format=esm
zntc bundle index.js --platform=react-native --rn-platform=ios -o main.jsbundle
zntc bundle --help
```

`zntc bundle <진입 파일>`은 `zntc --bundle <진입 파일>`과 같다. 이름이 `bundle`인 파일이나 폴더를
변환하려면 `zntc ./bundle`처럼 경로로 적는다. 명령은 첫 번째 인자로만 쓸 수 있다.

### Vite-style app builder

```bash
zntc dev [root]
zntc build [root]
zntc preview [outdir]
```

기본 앱 구조는 `index.html`, `public/`, `src/main.ts(x)`, `.env*` 이다.
`zntc build`는 HTML의 `<script type="module" src>`를 엔트리로 사용하고,
이름에 해시가 든 스크립트와 시트(`main-1a2b3c4d.js`, `main-1a2b3c4d.css`), 자산, 그 주소로 고친
`dist/index.html`을 출력한다. `--no-splitting`이어도 같고, HTML이 `<link>`로 거는 CSS도
`src/main-1a2b3c4d.css`처럼 해시가 든다. 스크립트와 시트는 이름이 같으면 내용도 같으므로 오래 캐시해도 된다.
HTML이나 HTML이 거는 CSS에 적은 이미지는 `logo.png`처럼 원래 이름을 쓴다. `public/` 파일은
변환 없이 outdir 루트로 복사하며 번들 산출물과 충돌하면 에러를 낸다.

> **`@zntc/web` 필요** (#2539) — `zntc dev` / `zntc preview` / `zntc build` (app 모드) 는
> `@zntc/web` 패키지를 lazy import 한다. `@zntc/core` 단독 install 사용자가 app
> 모드를 호출하면 친화 에러 메시지 + exit 1. 설치:
>
> ```bash
> bun add -D @zntc/web        # 또는 npm i -D @zntc/web
> ```
>
> `zntc <파일>` (한 파일 변환) / `zntc bundle <진입 파일>` (라이브러리 번들) 은 web 불필요.

**번들 옵션은 모두 쓸 수 있다.** `--target`, `--browserslist`, `--external`, `--loader`, `--drop`, `--conditions`, `--inject` 등
`zntc bundle`이 받는 옵션을 `zntc build`와 `zntc dev`도 플래그와 설정 파일로 받는다. 페이지가 스스로 정하는 것은 플래그로 주면
오류이고, 설정 파일에 있으면 이름마다 한 번 경고하고 넘어간다. 그래서 `zntc bundle`과 `zntc build`가 설정 파일 하나를 함께 쓸 수 있다:
`entryPoints`(HTML에 적은 스크립트가 진입점이다), `format`·`outputExports`·`globalName`·`globals`(ES 모듈이다), `platform`·`rnVersion`
(항상 브라우저용이다), `outfile`·`output`(`--outdir`만 고를 수 있다), `preserveModules`·`scopeHoist: false`(스크립트를 항상 합친다).

설정 파일은 두 명령이 함께 읽으므로, 한쪽에만 뜻이 있는 설정은 다른 쪽에서 조용히 넘어간다. 예를 들어 `entryNames`와 `metafile`은
`zntc build`에만, `server`는 `zntc dev`에만 쓰인다. 플래그로 주면 그 명령에 효과가 없다는 오류가 난다. `zntc dev`는 소스맵을 항상 제공한다.

앱에만 있는 옵션:

- `--entry-html <file>` — 기본 `index.html`
- `--public-dir <dir|false>` — 기본 `public`
- `--base <path>` — HTML/CSS asset URL prefix
- `--lazy` — 동적 `import()` 타겟을 on-demand 로 컴파일. 동적 청크는 처음 빌드에 파싱·출력하지
  않고, 브라우저가 그 청크를 실제로 요청할 때 그 모듈만 컴파일해 응답한다. 진입하지 않은 라우트는
  파싱조차 안 하므로 라우트가 많은 앱일수록 cold-start 가 빨라진다. 파일을 편집해도 미요청 청크는
  계속 지연 상태로 유지된다. 같은 청크를 동시에 요청하면 한 번만 빌드하고 JS와 CSS가 모두 저장된 뒤 응답한다.
  이미 방문한 경로에서 모듈 본문만 바꾸면 의존 관계를 재사용할 수 있다. 새 경로를 방문하거나 import를
  바꾸면 그래프를 다시 탐색한다. 분할 청크에서 모듈 단위 갱신을 지원하지 않는 변경은 페이지를 새로 고친다.
  기본값은 꺼짐이며 프로덕션 `zntc build`는 모든 청크를 출력한다.
- `--loader:.ext=type`, `--asset-names=<pattern>`, `--asset-inline-limit=<bytes>` — 자산 옵션. 이미지/폰트/미디어 확장자는 기본
  `file` 로더가 붙으므로 보통은 무설정으로 동작한다 — 아래 [Asset / RN](#asset--rn) 참고.
- `--entry-names`, `--chunk-names`, `--css-names` — 기본은 `[name]-[hash]`이다. `[hash]`를 빼면 브라우저가 옛 파일을 계속 쓸 수 있다.
  HTML이 거는 시트는 패턴에 `[dir]`이 없어도 폴더를 유지한다.
- `--mode`, `--env-prefix`, `--env-dir`, `--outdir`, `--port`, `--host`, `--proxy`, `--certfile`, `--keyfile`
- `--allowed-hosts <hosts>` — 개발 서버가 추가로 응답할 호스트. 아래 [접근 제한](#dev-server-접근-제한) 참고
- `--jsx`, `--jsx-dev`, `--jsx-import-source`, `--jsx-factory`, `--jsx-fragment` — JSX runtime. 미지정 시
  앱의 `tsconfig.json` `compilerOptions.jsx` / `jsxImportSource`를 읽어 적용한다 (`zntc bundle`과 동일
  우선순위: CLI > tsconfig > default classic `React.createElement`). preact/solid 등 비-React JSX 앱은
  tsconfig에 `"jsx": "react-jsx", "jsxImportSource": "preact"`만 지정하면 `zntc dev`/`zntc build` 모두 동작.
  `"jsx": "preserve"`는 브라우저가 실행할 수 없으므로 classic으로 컴파일한다.
- `-p`, `--project`, `--tsconfig-raw` — 앱이 쓸 tsconfig. 지정하지 않으면 `zntc dev`와 `zntc build` 모두
  진입 스크립트에서 가장 가까운 상위 `tsconfig.json`을 쓴다. `paths`는 그 값을 선언한 파일의 폴더를
  기준으로 하므로, 앱 밖의 tsconfig를 `extends`로 물려받아도 된다.

Env 로딩 순서는 `.env`, `.env.local`, `.env.{mode}`, `.env.{mode}.local`이며,
기본 prefix는 `VITE_`, `ZNTC_`이다. `import.meta.env.MODE/DEV/PROD/SSR/BASE_URL`,
`import.meta.env.KEY`, full `import.meta.env` object 접근을 지원한다.

앱 root에 `postcss.config.{js,mjs,cjs,json}` 또는 `.postcssrc*`가 있으면 Vite처럼
imported CSS 산출물에 자동 적용한다. Tailwind v4는 `postcss.config.mjs`에
`@tailwindcss/postcss` 플러그인을 설정하면 동작한다. `zntc dev`에서는 플러그인이 읽었다고
알린 파일(인라인된 partial, 클래스를 스캔한 JS/HTML 등)을 앱 root 안에서 수정하면 그 파일에
의존하는 CSS도 다시 만든다.

`zntc dev` 실행 중에 HTML, `public/` 파일, HTML이 참조하는 이미지를 수정하면 페이지를 다시
만들고 새로고침한다. HTML의 진입 스크립트가 바뀌면 서버를 다시 시작하지 않아도 새 스크립트를
번들하고 감시한다. 아직 없는 파일을 먼저 import한 경우에도 그 파일을 만들면 다시 번들한다. 앱 root 밖에 있어도 스타일이나 페이지가 실제로 쓰는 파일이면(링크로 설치된
워크스페이스 패키지, Tailwind `@source` 폴더, 앱 밖의 `--public-dir` 등) 같은 방식으로 갱신한다.
PostCSS·Sass·CSS Modules를 쓰는 앱도 원본을 있는 자리에서 읽는다. 만든 CSS만 임시 폴더에 쓰고, 끝나면 지운다.
`look.css`와 `look.scss`가 함께 있으면 서로 다른 스타일이다. `look.scss`만 있을 때는 `look.css`로 불러도 그 결과를 찾지만,
파일을 직접 읽는 PostCSS 플러그인의 `@import "./look.css"`는 찾지 못한다.

앱 밖의 스타일(공용 폴더, 워크스페이스 패키지)도 JS·CSS·HTML에서 바로 쓸 수 있다. 앱 안의 스타일과 똑같이
Sass → PostCSS → CSS Modules 순서로 처리하며, 설정은 앱의 것을 쓴다. `node_modules`에 설치된 패키지의 `.scss`와
`.module.css`도 같은 방식으로 처리하지만, 일반 CSS는 배포된 그대로 쓰고 PostCSS를 거치지 않는다. 처리할 앱 밖의
스타일이 있으면 어떤 파일이 쓰이는지 알아내려고 한 번 더 번들하므로, 그때는 플러그인도 다시 실행된다.
`--outdir`을 지정하지 않으면 시작할 때 `.zntc-dev`를 비운다.

공백이나 한글, `%`가 들어간 파일 이름도 쓸 수 있다. HTML과 CSS `url()`의 주소는 `/%ED%95%9C%EA%B8%80.png`처럼 인코딩해서 적어도,
`/한글.png`처럼 그대로 적어도 같은 파일을 찾는다. `dev`와 `build`가 만드는 HTML·CSS·번들에는 브라우저가 그 파일을 요청하도록
인코딩한 주소를 넣는다. 이름에 `#`이나 `?`가 있는 파일은 HTML과 HTML이 연결한 CSS에서만 쓸 수 있다.

JS가 import한 CSS는 패키지의 CSS(`import 'lib/style.css'`)까지 모두 `zntc build`와 같은 순서로
`__zntc_bundle.css` 하나에 묶어 페이지에 연결한다. 개발자 도구에도 이 파일로 표시된다. HTML에서
`<link>`로 직접 연결한 CSS는 원래 주소를 그대로 쓴다.

HTML에 `type="module"`인 스크립트가 여러 개면 `dev`는 모두 한 번들에 담아 적힌 순서대로 실행한다. `<link>`로 연결한 CSS의
`@import`는 `dev`와 `build` 모두 그 자리에 펼치고, `screen`이나 `layer()` 같은 조건은 그대로 적용한다.

HTML의 `<script src>` 중 `type="module"`이 없는 것은 번들하지 않는다. 앱 안의 파일이면 `dev`와
`build` 모두 그대로 복사하고 주소를 맞춘다. 파일이 없으면 주소를 그대로 둔다.

React 앱에 `react-refresh`가 설치되어 있으면 컴포넌트를 저장해도 상태가 남는다. import와 같은 방법으로 찾으므로
앱 폴더뿐 아니라 그 위 폴더(워크스페이스 루트)에 설치해도 되고, 링크로 연결한 앱과 pnpm·bun의 격리 설치도 된다.
없으면 `react-refresh not found` 경고가 나오고, 저장할 때 페이지를 다시 불러온다.

`zntc dev`는 빌드 에러와 런타임 에러를 브라우저 오버레이로 표시한다. 빌드 에러는 터미널에도
`파일:줄:열: 이유` 형태로 나온다. 런타임 stack trace는
source map을 적용해 가능한 경우 원본 `main.ts:line:column` 위치로 보여준다.
세부 동작: [HMR.md § 에러 오버레이](./HMR.md#에러-오버레이).

### 브라우저 런타임 검증 (`zntc verify`)

```bash
zntc verify dist/index.html          # 정적 빌드 결과 검증
zntc verify dist/                    # 디렉토리 → index.html 자동
zntc verify http://localhost:3000/   # 실행 중인 서버 검증
```

빌드 산출물이 실제 브라우저에서 깨지는지 한 줄로 가드 — headless Chromium 으로 페이지를
띄우고 `pageerror` (uncaught + unhandledrejection) / `console.error` / 4xx 응답 /
request 실패를 수집한다. 이벤트 발견 시 **exit 1** 로 CI 가 fail 처리.

```bash
zntc verify dist/ --verify-json --verify-report=verify-report.json
zntc verify dist/ --verify-ignore "third-party warning" --verify-allow-console-error
```

- `--verify-timeout <ms>` — 페이지 로드 타임아웃 (기본 10000)
- `--verify-ignore <pattern>` — 매칭되는 console/url 이벤트는 무시 (정규식, 반복 가능)
- `--verify-allow-console-error` — `console.error` 는 exit 코드에 영향 없음 (pageerror 만 fail)
- `--verify-json` — 사람이 읽는 요약 대신 JSON 보고서를 stdout 에
- `--verify-report <path>` — JSON 보고서를 파일로 저장

다른 모드의 flag 와 격리하기 위해 모두 `--verify-` prefix.

**의존성**: Playwright peer/optional. 미설치 시 친화 에러 + exit 64.

```bash
npm install --save-dev playwright
npx playwright install chromium
```

타입체크와 유닛 테스트가 못 잡는 런타임 회귀 (ESM circular dep, TDZ, scope-hoist
오재작성, 누락된 리소스) 를 잡는 게 목적. 사용자가 `npx playwright` 로 한 번 설치하면
`zntc build && zntc verify dist/` 한 줄로 CI 검증 추가.

## 설정 파일 (`zntc.config.json` / `zntc.config.{ts,js,mjs,cjs,mts,cts}`)

### `zntc.config.json` — TranspileOptions defaults

CLI 실행 시 cwd에 `zntc.config.json`이 있으면 자동으로 로드되어 기본값으로 사용된다.
**우선순위: CLI 인자 > config.json**.

스키마는 `zig build schema`로 생성되는 `transpile-options.schema.json`과 일치하며,
`"$schema": "./transpile-options.schema.json"` 선언으로 VSCode 등에서 자동완성된다.

읽는 필드는 [CONFIG.md의 표](./CONFIG.md#옵션별-source-매핑)에 있다. 네이티브 실행 파일(`zig-out/bin/zntc`)은 그중 플래그가 있는 것을 읽는다.
`define`, `alias`, `loader`는 객체로 쓴다. 플러그인처럼 읽지 않는 필드는 이름을 적어 경고한다.

`outfile` 또는 `outdir` 계산 결과가 입력 파일과 같으면 기본적으로 에러가 난다.
정말 제자리 덮어쓰기가 필요한 경우에만 `--allow-overwrite` 또는
`allowOverwrite: true`를 명시한다.

### Label block 제거

`--drop-labels=DEV,TEST`는 지정한 labeled statement 전체를 제거한다. `--drop=console` /
`--drop=debugger`와 독립적인 옵션이며, 프로덕션 전용 dead block을 묶어 제거할 때 쓴다.

### Pure callee hint

`--pure:<callee>`는 반복 지정할 수 있으며, 매칭되는 unused call/new expression을 기존
`@__PURE__` annotation과 같은 DCE 후보로 표시한다.

지원 패턴은 `makeElement`, `React.createElement` 같은 exact identifier/static member
callee와 `PropTypes.*` 같은 namespace wildcard이다. Computed member
(`React["createElement"]`)와 optional-chain callee(`React.createElement?.()`)는 매칭하지 않는다.

```bash
zntc --bundle src/index.ts --drop-labels=DEV,TEST
zntc --bundle src/index.ts --pure:React.createElement --pure:PropTypes.*
```

### 주입 파일 (`--inject:<파일>`)

파일을 진입점이 불러오는 어떤 모듈보다 먼저 실행한다. 그 파일이 내보낸 이름은, 선언하지 않고 쓰는 모듈에
자동으로 import 된다. 설정 파일에서는 `inject: ['./shim.js']` 로 적고, JS API 에는 절대 경로를 준다.

```js
// shim.js
export { Buffer } from 'buffer';
export * as React from 'react'; // `--jsx=classic` 이 만드는 React.createElement 에도 연결된다
```

- 같은 이름을 스스로 선언한 모듈은 건드리지 않는다. 주입 파일 자신에게도 적용하지 않는다.
- 아무도 쓰지 않는 이름은 번들에 남지 않는다. 다만 `--preserve-modules` 는 파일마다 내보내는 이름을 그대로 둔다.
- 여러 파일이 같은 이름을 내보내면 먼저 지정한 파일의 것을 쓴다. `--define` 이 같은 이름을 바꾸면 그쪽이 우선한다.
- `export default` 와 `export * from` 으로 나가는 이름은 연결하지 않는다. 이름을 직접 적어서 내보낸다.

### 라이선스 주석 (`--legal-comments=<mode>`)

`/*!` 나 `//!` 로 시작하거나 `@license`, `@preserve` 가 들어 있는 주석을 JS 와 CSS 번들에서 어떻게 할지 정한다.

| 값         | 동작                                                                        |
| ---------- | --------------------------------------------------------------------------- |
| `eof`      | 출력 파일 끝에 한 번씩 모은다. 기본값이다 (개발 서버와 RN 은 `none`).       |
| `inline`   | 원래 자리에 둔다.                                                           |
| `none`     | 지운다.                                                                     |
| `linked`   | `<출력 파일>.LEGAL.txt` 로 옮기고, 출력 파일 끝에 그 이름을 적는다.         |
| `external` | `<출력 파일>.LEGAL.txt` 로만 옮긴다.                                        |

### 출력에 쓰는 글자 (`--ascii-only`, `--quotes=<style>`)

두 옵션은 모듈의 코드뿐 아니라 번들러가 덧붙이는 코드까지 출력 파일 전체에 적용한다.

- `--ascii-only`: 이름, 문자열, 템플릿, 정규식의 ASCII 아닌 글자를 `\uXXXX` 로 쓴다. JSX 를 그대로 내보낼 때는
  `&#xXXXX;` 를 쓴다. `--charset=utf8` 을 함께 주면 그쪽이 우선한다.
- `--quotes=double|single|preserve`: 문자열 따옴표. 기본값은 `double` 이다. Module Federation 빌드에서는
  `single` 을 적용하지 않는다.
- `--banner` 와 `--footer` 로 넣은 글, 라이선스 주석은 적힌 그대로 둔다. 태그 함수가 읽을 수 있는
  템플릿 원문(`String.raw` 등)도 뜻이 달라지므로 바꾸지 않는다.

### JSX pragma 주석 (per-file override)

파일 주석으로 그 파일만의 JSX 설정을 지정할 수 있다 (esbuild/TS/Babel 동일).
**우선순위: file pragma > tsconfig / CLI 옵션 > 기본값.**

- `/** @jsx h */` — classic factory (= `--jsx-factory`)
- `/** @jsxFrag Fragment */` — classic fragment (= `--jsx-fragment`)
- `/** @jsxRuntime automatic|classic */` — JSX 런타임 모드 (= `--jsx`)
- `/** @jsxImportSource preact */` — automatic import source (= `--jsx-import-source`)

`//` 한 줄 주석(`// @jsx h`)도 인식한다. `@jsx` / `@jsxFrag` 는 effective 런타임이
classic 일 때만 효과가 있다 (automatic 모드는 factory 를 안 쓰므로 무시). 프로젝트는
React(`jsx: react-jsx`)인데 특정 파일만 preact / `@emotion/react` 로 쓰고 싶을 때:

```tsx
/** @jsxImportSource preact */
import { render } from "preact";
export const App = () => <p>preact only here</p>;
```

### 플러그인은 `@zntc/core` JS API로 (npm 배포 CLI)

JS 플러그인을 쓰려면 npm 배포 CLI(`packages/core/bin/zntc.mjs`)를 사용. 내부적으로
`@zntc/core` NAPI로 in-process 실행하여 Vite/Rollup 스타일 플러그인(`resolveId`,
`load`, `transform`, `renderChunk`, `generateBundle`, `buildStart`, `buildEnd`,
`closeBundle`)을 지원. 상세: [PLUGINS.md](./PLUGINS.md).

> Zig 독립 바이너리(`zig-out/bin/zntc`)는 JS 플러그인 비지원 (builtin 플러그인만).
> 이전의 `--plugin` / `zntc.config.{ts,js}` 자동 로드는 D101로 제거됨.

## @zntc/core 요약

```typescript
import {
  init,
  transpile,
  buildSync,
  build,
  buildAppSync,
  prepareAppDevSync,
  watch,
  vitePlugin,
} from '@zntc/core';
init();

transpile(src, opts); // 단일 파일 in-memory 변환. filename 생략 시 JS로 파싱
buildSync(opts); // 동기 번들링 (JS 플러그인 미지원 — 데드락 방지)
await build(opts); // 비동기 번들링 (플러그인 가능)
buildAppSync(opts); // HTML entry app build
prepareAppDevSync(opts); // dev server용 HTML/env/public 준비 + entry path 반환
watch(opts); // 증분 빌드 + 파일 감시 (WatchHandle.stop()으로 종료)
```

### TranspileOptions 주요 필드

`target`, `sourcemap`, `minify`, `jsx`, `jsxImportSource`, `flow`, `format`,
`platform`, `quotes`, `dropConsole/Debugger`, `experimentalDecorators`,
`emitDecoratorMetadata`, `useDefineForClassFields`, `asciiOnly`, `browserslist`, `define`.
TypeScript/TSX 문법은 `filename: "input.ts"` 또는 `"input.tsx"`처럼 source type을 명시해야 한다.

### TranspileResult

```typescript
{ code: string; map?: string; errors?: string }
```

`errors`는 시맨틱 에러가 있을 때 CLI와 동일한 rich diagnostic 텍스트로 렌더링된 문자열
(**tsc 호환 정책**: 에러가 있어도 `code`는 함께 반환). 플레이그라운드/IDE는 이 필드를 파싱해 마커로 표시.

### BuildOptions — 플러그인 훅

esbuild 스타일: `onResolve`, `onLoad`, `onTransform`, `onRenderChunk`, `onGenerateBundle`,
`onBuildStart`, `onBuildEnd`, `onCloseBundle`.

- `onResolve`는 `{ disabled: true }` 반환 시 해당 import를 빈 모듈로 처리.
- `build()` 호출 순서: `buildStart → (NAPI build) → buildEnd → write → closeBundle`.
- `watch()` 호출 순서: `buildStart → (NAPI build/rebuild) → buildEnd → onReady/onRebuild → closeBundle`
  (초기 build와 매 rebuild마다 호출).

### Rollup/Vite 호환 어댑터

- `vitePlugin({ name, resolveId, load, transform, renderChunk, generateBundle, buildStart, buildEnd, closeBundle })` — 모든 훅 async 지원
- `@zntc/vite-plugin` — Vite의 esbuild transform을 ZNTC로 교체 (`zntc()` 플러그인)

상세: [docs/PLUGINS.md](./PLUGINS.md)

## 주요 동작 포인트

### Top-level await 라이브러리의 외부 소비

비동기 초기화가 필요한 CJS 라이브러리는 `require()`의 반환값을 기다린 뒤 사용한다.
초기화 중 발생한 오류도 이 Promise의 거부로 전달된다. 비동기 초기화가 없는
라이브러리는 기존 동기 반환값을 유지한다.

번들할 때는 `import`나 `export`가 없어도 함수 밖에서 `await`를 쓰는 파일은 ES 모듈이다. 모듈로
읽으면 오류가 나고 스크립트로 읽으면 맞는 파일(`var await = ...` 등)만 스크립트로 남는다. 파일
하나만 변환할 때는 모듈로 보지 않고, `await`가 없는 타겟이면 전체를 async 함수로 감싼다.

번들 안에서 top-level `await`를 쓰는 모듈이나 그런 모듈을 import하는 모듈을 `require()`로
부르면 빌드 오류 `ZNTC0107`이다. `require()`는 기다릴 수 없어 값이 아직 없는 객체를 받기
때문이다. `import`나 `await import()`로 부른다. 같은 파일이 그 모듈을 `import`도 하면 먼저
끝나 있으므로 `require()`도 쓸 수 있다.

```js
async function main() {
  const library = await require('./library.cjs');
  console.log(library.value);
}
main().catch(console.error);
```

| 출력 | 비동기 entry의 완료 값 |
| --- | --- |
| CJS `output.exports=auto` | default-only는 default 값, 그 외는 namespace |
| CJS `output.exports=named` | namespace |
| CJS `output.exports=default` | default 값; named export가 섞이면 기존처럼 빌드 오류 |
| IIFE / UMD | 기존 namespace를 완료 값으로 갖는 Promise |

CJS `output.exports=none`은 공개 반환값을 만들지 않는 기존 계약을 유지한다.
이 모드는 외부에서 `require()`를 기다리는 라이브러리 API로 사용하지 않는다.
공개 namespace의 이름과 getter는 유지하며, callable `then` export는 네이티브
동적 `import()`와 같은 Promise assimilation 규칙을 따른다.

ESM의 청크 분할 또는 모듈 보존 출력에서 타깃이 top-level await를 지원하지 않고,
실제로 남은 비동기 초기화를 외부 모듈 소비자가 기다릴 수 없다면 `ZNTC0001`
(`top_level_await_target`)로 거절하며 출력 파일을 게시하지 않는다. 트리 셰이킹이나
라벨 제거로 해당 초기화가 제거된 경우, 네이티브 top-level await 출력, 등록된
완료 대기 계약이 있는 CJS/IIFE, 기존 단일 ESM 출력에는 이 제한을 적용하지 않는다.

이 반환 계약은 타깃의 기존 지원·진단 정책을 바꾸지 않는다. 예를 들어 async를
지원하지 않는 타깃의 일부 `export const x = await ...` 입력은 계속 오류다.

### 파일 하나를 CommonJS로

`transpile(code, { format: 'cjs' })`과 `zntc a.ts --format=cjs`는 번들 없이 파일 하나를 CommonJS로 바꾼다. `import` 대상은 읽지 않고 `require("쓴 그대로")`로 남긴다.

- 이름 있는 export와 default를 함께 쓸 수 있다. `exports`의 값은 getter라서 나중에 바뀐 값도 보인다. 가져온 이름도 쓸 때마다 모듈에서 읽는다(`import_Pkg.name`).
- `import`는 코드보다 먼저 실행된다. `export *`는 default를 넘기지 않고, 파일 자신의 이름이 우선한다.
- `import`나 `export`가 있는 파일에는 `__esModule`이 붙는다. `require()`로 읽는 쪽에서는 default가 `exports.default`다. 번들은 default만 있으면 `module.exports = value`로 쓴다. `outputExports`(`--output-exports=auto`)를 직접 쓰면 두 출력이 같다. 이유는 [DECISIONS D090](./DECISIONS.md)
- default import는 `__esModule`이 있는 패키지에서는 `exports.default`, 그 밖에는 `module.exports`다(`.mjs`와 `.mts`는 언제나 `module.exports`). `tsconfig.json`에 `"esModuleInterop": false`가 있으면 TypeScript처럼 언제나 `exports.default`를 읽는다.
- 최상위 `await`가 있는 파일은 CommonJS로 바꿀 수 없다(오류).

### 출력 포맷의 기본값

`format`을 쓰지 않으면 출력 파일의 확장자를 따르고(`.mjs`는 `esm`, `.cjs`는 `cjs`), 그 밖에는 `esm`이다. 파일이 하나인 React Native 번들만 `iife`다.
파일이 여러 개면 `--out-extension:.js=.mjs`의 확장자를 본다. 한 파일 변환(`zntc a.ts -o a.cjs`), `build()`와 `transpile()`의 `outfile`도 같다.
Node는 두 확장자를 한 가지로만 읽으므로, `--format`을 직접 써서 확장자와 어긋나면 경고한다. 이유는 [DECISIONS D107](./DECISIONS.md)

브라우저에서는 `<script type="module">`로 불러온다. 그냥 `<script>`로 부르면 번들의 최상위 변수가 모두 전역 변수가 되고, `import`나 `export`가 있는 번들은 실행되지 않는다. 클래식 스크립트가 필요하면 `--format=iife`를 쓴다.

`globalName`과 `globals`는 `iife`와 `umd`에서만 쓰인다(`globals`는 `amd`도). 포맷 없이 쓰면 무시된다고 경고한다.

### 플랫폼 프리셋

- `--platform=browser` + `--bundle` → `NODE_ENV=production` 자동 define + Node 빌트인 빈 모듈 대체
- `--platform=node` → Node 빌트인(`node:fs`, `fs`, 서브패스 포함) 자동 external
- `--platform=react-native` → RN 프리셋: `.ios.*` / `.android.*` / `.native.*` 확장자, `react-native` main-field / exports 조건, `--flow` 자동 활성화
  - `--format` 을 쓰지 않으면 번들 전체를 함수로 감싼다(`iife`). 최상위 변수가 전역(`ErrorUtils`, `Event` 등)을 덮어쓰지 않게 하기 위해서다. `--splitting` · `--preserve-modules` 는 `esm` 이다. 이유는 [DECISIONS D106](./DECISIONS.md)
  - 기본(버전 미지정)은 보수적 Hermes 프리셋 — 화살표 함수와 generator는 그대로 두고, class · async function · `let`/`const`는 ES5로 다운레벨
  - `--rn-version=<spec>`을 함께 주면 **RN 버전별 정밀 다운레벨**. 진실 소스는 [RN javascript-environment 문서](https://reactnative.dev/docs/javascript-environment)의 "JavaScript Syntax Transformers" 목록 — 문서에 있는 기능(class/async/destructuring/optional-chaining 등)은 **네이티브로 유지**하고(그 버전의 `hermesc`가 컴파일하지 못하는 문법은 예외), 문서에 없는 기능(logical-assignment, class static block, top-level await, using, 일부 regex)만 다운레벨한다. `let`/`const`는 문서에 있지만 어느 Hermes도 명세대로 실행하지 않아 항상 `var`로 바꾸고, generator는 문서에 없지만 모든 버전이 명세대로 실행해 그대로 둔다([DECISIONS D113](./DECISIONS.md)).
  - `--rn-version`은 `--platform=react-native`를 함의(별도 지정 불필요). 연산자: `0.80` / `>=0.74` / `==0.76`은 그 버전 기준, `<=0.84` / `<0.84`는 가장 보수적(가장 낮은 지원 버전 기준)으로 다운레벨. 예: `zntc --bundle app.tsx --rn-version ">=0.74"`
  - **지원 버전**: RN **0.70 ~ 0.85 (+ latest)**. 분기점은 **0.84** 하나다. 문서는 모든 버전에 class와 async function을 적었지만, 0.83까지의 `hermesc`는 둘을 컴파일하지 못하므로 0.84 전에는 다운레벨한다. 0.70 미만은 0.70으로, 범위 초과는 최신으로 클램프. 입력은 `major.minor` 형식 필수(`74` 같은 단일 정수 거부). RN이 향후 목록을 바꾸면 버전 분기점(change-point)을 추가해 해당 버전부터 다르게 분기한다.
  - **출력 크기 효과** (합성 fixture — class/async/generator 120개, src ~93KB, `--minify`):

    | 모드 | minified raw | gzip |
    | --- | --- | --- |
    | `--platform=react-native` (blunt, 사실상 ES5) | 184 KB | 7.0 KB |
    | `--rn-version 0.84` (정밀) | **82 KB (−55%)** | **5.6 KB (−20%)** |
    | 참고: `--target=esnext` (다운레벨 없음, 천장) | 66 KB | 3.1 KB |

    class/async/generator 를 네이티브로 보존해 ES5 보일러플레이트(`_inherits`/`_createClass`/regenerator state machine)를 제거한 결과. precise→native 잔여 gap 은 #1299 안전망(arrow→function, let/const→var) + private-field 다운레벨. (합성 벤치라 실앱 수치는 코드 구성에 따라 달라짐.)
- `--platform=react-native --hermes-bytecode` → JS 대신 Hermes 바이트코드를 출력 파일에 쓴다. `zntc bundle` 전용
  - 프로젝트에 설치된 `react-native` 가 쓰는 `hermesc` 로 만든다. 찾는 순서: `HERMES_CLI_PATH` → `REACT_NATIVE_OVERRIDE_HERMES_DIR` 와 소스에서 빌드한 Hermes → `react-native/sdks/hermesc`(0.82까지) → `react-native` 가 의존하는 `hermes-compiler`(0.83부터). 없으면 찾아본 경로를 모두 적은 오류로 끝난다
  - 최적화 옵션은 React Native 의 빌드 스크립트와 같다. 기본 `-O`, `--dev` 이면 `-Og`
  - 소스맵을 켜면 `react-native/scripts/compose-source-maps.js` 로 두 맵을 합쳐, 바이트코드 위치가 원본 소스로 바로 이어진다. `--sourcemap-debug-ids` 의 ID도 남는다
  - Xcode 와 Gradle 의 release 빌드는 번들을 받은 뒤 직접 `hermesc` 를 돌린다. 이 옵션은 OTA 업데이트처럼 번들만 따로 만들 때 쓴다
  - JS API: `@zntc/react-native` 의 `compileHermesBytecode({ projectRoot, code, map?, dev? })`, `findHermesCompiler(projectRoot)`
- `--packages=external` → 모든 bare package import를 external 처리. relative/absolute import는 기존처럼 번들

### React Native CLI 명령 (`react-native start` / `bundle`)

앱의 `react-native.config.js` 에 등록하면 `@react-native-community/cli` 의 `start` 와 `bundle` 이
ZNTC 로 돈다. `run-ios` · `run-android` 가 띄우는 서버와 Gradle release 빌드도 이 명령을 쓴다.

```js
module.exports = {
  commands: require('@zntc/react-native/commands'),
};
```

- Xcode 는 등록한 명령을 보지 않고 React Native 의 `scripts/bundle.js` 를 부른다. `ios/.xcode.env` 에
  `export CLI_PATH="$PROJECT_DIR/../node_modules/react-native/cli.js"` 를 더해야 ZNTC 를 쓴다.
- 명령은 받은 옵션을 `zntc` CLI 의 옵션으로 바꿔 실행할 뿐이다. 설정 파일과 `.env` 는 `zntc` 와 똑같이 읽는다.
- Metro 에만 있는 옵션은 경고하고 무시한다. `--config metro.config.js` 도 그렇다.
- `start` 는 `--host` 가 없으면 설정의 `server.host`, 그것도 없으면 모든 주소로 연다. `zntc dev` 의 기본값은 `localhost` 다.
- 사용법과 옵션 목록: `documents/src/content/docs/guides/react-native.md`

### React Native CLI 초기화

기존 React Native CLI 프로젝트에 ZNTC를 얹을 때는 `@zntc/init`을 사용한다.
Expo 프로젝트는 `metro.config.js` 를 `withZntc()` 로 감싸면 된다. 명령은 Expo CLI 의 것을 그대로 쓴다([RFC_EXPO.md](./RFC_EXPO.md)).

```bash
npx @zntc/init
npx @zntc/init --help
```

도움말 출력:

```text
Usage: zntc-init [react-native] [options]

Overlay ZNTC onto an existing React Native CLI project.

Options:
  --root <dir>               Project root (default: cwd)
  --platform <ios|android>   Default platform for the start script (default: ios)
  --zntc-version <range>     Version range for @zntc packages (default: latest)
  --package-manager <pm>     Install command hint: bun, npm, pnpm, or yarn
  --no-metro-fallback        Do not add Metro fallback scripts
  --commands                 Keep the scripts. Register ZNTC for react-native start and
                             bundle, for Xcode and for Gradle instead
  --force                    Overwrite an existing zntc.config.ts
  --dry-run                  Print planned changes without writing files
  --help, -h                 Show this help message
```

주요 옵션:

- `--root <dir>` — 프로젝트 루트. 기본값은 현재 디렉터리
- `--platform <ios|android>` — `start` script의 기본 RN platform. 기본값은 `ios`
- `--zntc-version <range>` — 추가할 `@zntc/core` / `@zntc/react-native` 버전 범위. 기본값은 `latest`
- `--package-manager <bun|npm|pnpm|yarn>` — 초기화 후 출력할 install 명령 힌트
- `--no-metro-fallback` — `start:metro` / `bundle:metro:*` fallback script를 추가하지 않음
- `--commands` — script 를 바꾸지 않는다. 대신 `react-native.config.js` 와 `ios/.xcode.env` 를 설정해 위의 "React Native CLI 명령" 방식으로 쓴다. 이미 있는 `react-native.config.js` 는 고치지 않고 넣을 내용을 출력한다
- `--force` — 기존 `zntc.config.ts` 덮어쓰기
- `--dry-run` — 파일을 쓰지 않고 변경 계획만 출력
- `--help`, `-h` — 도움말 출력

초기화는 native shell을 새로 만들지 않는다. `package.json`에 `@zntc/core`,
`@zntc/react-native`, ZNTC-first `start` / `bundle:*` scripts를 추가하고,
기존 `react-native start`와 `react-native bundle`은 `start:metro` /
`bundle:metro:*` fallback script로 보존한다. `zntc.config.ts`가 없으면 기본 RN CLI
설정을 생성하고, 기존 파일은 `--force` 없이는 덮어쓰지 않는다.

### Watch / Serve

- `--watch` / `--serve` — 증분 빌드 (PersistentModuleStore + ResolveCache 보존, 변경 모듈만 재파싱)
- 번들 감시 중 `tsconfig.json`이나 `extends` 대상이 바뀌면 경로 별칭과 JSX 설정을 다시 읽고 전체 번들을 갱신한다. 자동 탐색 중 더 가까운 설정 파일을 만들거나 삭제해도 반영된다. CLI에서 직접 지정한 값이 우선하며 `--tsconfig-raw`를 쓰면 파일 기반 TypeScript 설정을 탐색하지 않는다.
- 지금 쓰는 파일보다 import가 먼저 찾을 파일이 생기면 다시 번들한다. `Button.js` 옆에 만든 `Button.ios.js`나 `Button.ts`, `index`가 있는 폴더 옆에 만든 파일, `paths`에서 앞에 적은 폴더에 만든 파일이 그렇다. 지우면 원래 파일로 돌아간다. `node_modules` 안에서는 살피지 않는다.
- 네이티브 CLI의 분할 및 모듈 보존 빌드에서 `--outdir`을 생략하면 감시 중에도 `tsconfig`의 `outDir`을 따른다. `outDir`이 사라지면 출력 오류를 보고하고, 유효한 경로가 돌아온 뒤 저장을 재개한다. `sourceMap`을 켜면 새 빌드와 같은 작업 디렉터리를 기준으로 원본 경로를 기록한다.
- 네이티브 CLI의 `--bundle --watch`는 작업 디렉터리에서 `zntc.config.json`을 만들거나 변경하거나 삭제하면 원래 인자로 설정을 다시 계산한다. `--clean`은 최초 실행 때만 적용된다. `--watch-json`은 설정 변경 시 두 번째 `ready` 없이 `rebuild`와 `graph_changed: true`를 보낸다.
- JS API `watch()` — `onReady` / `onRebuild`는 Promise 반환 가능. 플러그인 lifecycle은 초기 build와 매 rebuild마다 `buildStart → (NAPI build/rebuild) → buildEnd → onReady/onRebuild → closeBundle` 순서로 호출
- JS CLI의 `--bundle --serve`는 첫 빌드 결과를 처리한 뒤 HTTP 요청을 받는다. 출력 위치를 지정하지 않으면 서빙 폴더의 `.zntc-serve`에 번들을 쓴다.
- `--watch-json` — NDJSON 이벤트를 stdout으로 출력한다. JS CLI에서 번들도 저장하려면 `--outfile` 또는 `--outdir`를 지정한다.
- `--watch-folder` / `watchFolders` — 모듈 그래프 바깥 파일의 생성·변경·삭제도 감지한다. 시작할 때 없던 폴더가 파일을 포함한 채로 생기거나 기존 폴더가 교체돼도 다시 감시한다. 폴더 스캔은 `node_modules`, `.git`, `.zntc-*`와 현재 감시 세션이 쓴 출력 파일을 건너뛴다. 그래프에 속한 입력은 폴더 필터와 독립적으로 감시한다.
- JS API의 `modulePaths`에는 워커와 아직 없는 해석 후보도 포함된다. 개발 페이지에 연결할 스타일은 빌드 결과와 감시 이벤트의 `cssModules`에 담긴다.
- `resolver.blockList` — 특정 경로를 resolve에서 제외 (Metro `resolver.blockList` 호환)
- `resolve.fallback` — 해석 실패 시 대체 매핑 (webpack `resolve.fallback` / Metro `extraNodeModules` 호환)

### Dev server 외부 인터페이스

- `/sse/events` — SSE 빌드 이벤트 (`server_ready`, `watch_change`, `bundle_build_*`, `cache_reset`)
- `/reset-cache` — Control API, 외부에서 캐시 무효화 트리거

상세: [docs/HMR.md](./HMR.md)

### Dev server 접근 제한

개발자가 방문한 웹사이트가 앱의 소스를 읽지 못하도록 `--serve`, `zntc dev`, `zntc preview`는 다음을 확인한다.
막은 요청에는 이유와 필요한 옵션을 적어 403으로 응답한다. 네이티브 CLI와 JS CLI의 규칙은 같다.

- `Host`가 `localhost`, `*.localhost`, IP 주소, `--host`로 지정한 이름일 때만 응답한다.
- 이 컴퓨터의 페이지(`localhost`, `*.localhost`, `127.*`, `[::1]`)와 서버와 같은 호스트의 페이지에만 CORS 헤더를
  보낸다. 포트는 달라도 된다. IP 주소로 된 웹사이트도 있으므로 다른 IP 주소의 페이지는 허용하지 않는다.
- HMR WebSocket, `/sse/events`, `/reset-cache`는 그 밖의 페이지에서 쓸 수 없다. 다른 사이트의 `<script src>`도
  막는다. CORS 없이도 번들을 실행해 등록된 모듈을 읽을 수 있기 때문이다.
- 터널, 리버스 프록시, 배포된 Module Federation host처럼 다른 이름을 쓰려면 `--allowed-hosts=a.example,.b.example`이나
  `server.allowedHosts`(JS CLI), `startDevServer({ allowedHosts })`로 허용한다. `.`으로 시작하면 하위 도메인을 포함한다.
- `.env`, `.env.*`, `.envrc`, `.npmrc`, `.yarnrc.yml`, `*.pem`, `*.key`, `*.crt`, `.git` 아래의 파일, `zntc.config.*`,
  `zntc.workspace.*`와 서빙 폴더 밖을 가리키는 심볼릭 링크는 제공하지 않는다. `node_modules` 안의 링크는 예외다.
- 요청 경로의 퍼센트 인코딩은 한 번만 풀고, 정적 파일·`--base`·`--proxy`를 모두 풀린 이름으로 비교한다. `%2F`, `%5C`,
  `%00`은 풀지 않으므로 경로 구분자가 되지 않는다. 잘못된 인코딩에는 400으로 응답하고, 프록시 규칙에 맞으면 받은
  그대로 백엔드에 넘긴다.

### ES 다운레벨링

- `--target=es5` ~ `es2025` / `esnext` 지원
- 엔진 타겟(`--target=chrome80,safari14,node16` 등)은 compat-table 기반 feature-level 다운레벨링
  — **CLI 와 JS API(`build`/`buildSync`/`transpile`)가 동일**하게 처리한다. `safari11` 처럼 공백
  없는 형태, `safari 11`(browserslist 표기), `chrome >= 87`(operator) 도 같은 파서를 쓴다
- 해석 불가한 target(`es2099`, `safari-11` 같은 오타)은 **에러**다 — 조용히 무시하지 않는다.
  CLI 는 `zntc: unknown target '...'` 로 종료하고, JS API 는 같은 메시지로 throw 한다
- ⚠️ **버전 없는 엔진 이름은 target 이 아니다.** `--target=node` / `target: 'node'` 는 `platform`
  과 혼동한 것이다. Zig CLI 는 **원래 에러**였지만 JS API·`bin/zntc.mjs` 는 조용히 무시했고,
  그래서 이 잘못된 형태가 널리 쓰였다(우리 README·패키지 빌드 스크립트에도 있었다).
  이제 양쪽 다 에러이며, 메시지가 바꿔야 할 옵션을 직접 알려준다:

  ```
  zntc: unknown target 'node' — did you mean --platform=node? --target is an ES version (es2020)
  or an engine version (node16, safari14)
  ```

  **마이그레이션** — 의도에 따라 둘 중 하나로 바꾼다:
  - 실행 환경을 지정하려던 것이면 → `--platform=node` / `platform: 'node'`
  - 특정 런타임 버전으로 다운레벨하려던 것이면 → `--target=node16` 처럼 **버전을 붙인다**
  - 다운레벨이 필요 없었다면(예전에 무시되던 상태를 유지) → **그냥 지운다**
- hashbang(`#!`)은 어떤 타겟에서도 지우지 않는다. 번들에서는 진입 파일의 것만 첫 줄에 남는다.
- ES2025: `using` / `await using` 다운레벨, duplicate named capture group (`/(?<y>..)|(?<y>..)/`) — es2018~es2024 타겟에서도 strip+`__wrapRegExp` 로 다운레벨 (#4199)

### 런타임 API 폴리필

- 기본값은 `runtimePolyfills: "off"` — 자동 core-js 주입은 명시해야 켜진다.
- CLI: `--runtime-polyfills=auto|usage|entry|off`, `--runtime-target=<query>` 반복, `--core-js=3.49`.
- JS API/config: `runtimePolyfills`, `coreJs`. 타겟은 Rspack/SWC `env.targets`와 같은 Browserslist query 배열로
  `runtimePolyfills: { targets: ["chrome >= 87", "safari >= 14"] }`처럼 지정한다.
- `auto`/`usage`는 resolve/load/transform 이후 실제 번들 그래프에서 `replaceAll`, `Map`, `Set`, `Promise`,
  `Array.prototype.at`, `Object.hasOwn`, `structuredClone` 사용을 감지해 타겟 미지원 core-js 모듈만 주입한다.
- `entry`는 타겟 기준 필요한 `core-js/modules/es.*` / `web.*`를 엔트리 prelude에 포괄 주입한다.
- 타겟 예: `ios_saf 12`, `iOS >= 12`, `chrome >= 85`, `android >= 5`,
  `samsung >= 14`, `node 18`. `ios12`, `node18`, `iPhone 8`, `Galaxy S10`
  같은 compact shorthand와 피지컬 디바이스 이름은 지원하지 않는다.

### CSS 번들링

- `import './x.css'` → 별도 CSS 파일 자동 생성
- `@import` 체인 인라이닝 (Zig 네이티브 스캐너)
- `--minify` 시 Lightning CSS (optionalDependency)로 CSS minify
- **`url()` 자산 방출 + 재작성** (#4466) — CSS 본문의 `url()` / `image-set()` 이 가리키는 자산을
  JS import 자산과 동일하게 해시 방출하고 url 을 재작성한다. 예전엔 url() 을 통째로 무시해
  자산이 dist 에 안 나오고 CSS 는 원문 그대로였다 (→ 런타임 404).
  - 대상: `@font-face { src: url(...) }`, `background` / `background-image`, `border-image`,
    `cursor`, `mask-image`, `list-style-image`, CSS 커스텀 속성,
    `image-set()` / `-webkit-image-set()` (bare string 포함)
  - `url(./img/hero.png)` → `url("./hero-a1b2c3d4.png")`. `--public-path` 가 있으면 그 prefix,
    없으면 출력 CSS 위치 기준 상대경로
  - `?query` / `#fragment` suffix 보존 — `url(./f.eot?#iefix)` → `url("./f-a1b2c3d4.eot?#iefix")`
    (IE9 훅), `url(./i.svg#icon)` 도 fragment 유지
  - **`./` 없는 bare 도 재작성** (#4485, 순서는 #4604) — CSS 스펙상 `url()` 의 base 는 스타일시트
    자신의 URL 이라 `url(logo.png)` 와 `url(./logo.png)` 는 같은 파일이다. 해석 순서는
    **`--alias` > 형제 파일 > tsconfig `paths` > node_modules 패키지** (esbuild 동일) —
- `--external-alias:K=V` — external 지정자 `K` 를 `V` 라는 이름으로 **방출**한다 (rollup `output.paths` 대응). `--alias` 와 달리 해석에는 관여하지 않는다. JS API 는 `externalAlias: { K: 'V' }`.
    `url(logo.png)` 는 **정확히 그 이름의** 형제 파일이 있으면 그걸로 가고, 없으면 `paths` 매핑
    (`url(@/assets/logo.png)`) 이나 패키지 자산(`url(imgpkg/pic.png)`)으로 해석된다
    (확장자 추론으로는 형제가 이기지 않는다). CSS `@import` 는 아직 이 순서가 아니다 (#4611).
    단 `--packages=external` 을 켜면 bare 는 여전히 패키지로 간주돼 external 로 빠진다
    (원문 방출) — 이때는 `url(./logo.png)` 로 쓴다.
  - **재작성 제외**(원문 그대로 통과): `url(#gradient)` (SVG filter/gradient 참조 — 파일 아님),
    `url(/abs.png)` (절대경로 = `public/` 디렉토리 규약), `url(https://…)` / `url(//cdn…)` /
    `url(data:…)` / `url(blob:…)` (external)
  - 해석 실패 시 **경고 후 원문 유지** — 빌드를 깨지 않는다 (Vite 동작과 동일).
    메시지: `Cannot resolve CSS url() asset — left unchanged`

상세: [docs/BUNDLER.md](./BUNDLER.md)

### 진단 (Diagnostics)

파서/시맨틱 에러는 rich diagnostic 포맷으로 렌더된다 — 파일 경로, 라인/컬럼, 코드 프레임,
multi-span label(선언 위치 hint, 참조→정의 label), help hint, `ZNTCxxxx` 코드별 docs URL 포함.
CLI는 에러 시 exit 1, `@zntc/core`는 `TranspileResult.errors`에 문자열로 노출.

### Asset / RN

- **기본 asset 로더** (#4466) — 아래 확장자는 `--loader` 없이도 기본 `file` 로더가 붙는다.
  전엔 전부 `.none` 이라 `No loader is configured` 에러였다.
  - 이미지: `.png .jpg .jpeg .jfif .pjpeg .pjp .gif .svg .ico .webp .avif .bmp`
  - 폰트: `.woff .woff2 .eot .ttf .otf`
  - 미디어: `.mp4 .webm .ogg .mp3 .wav .flac .aac .opus .mov .m4a .vtt`
  - 기타: `.webmanifest .pdf`
  - 확장자 비교는 대소문자 무시 (`LOGO.PNG` 도 인식). **목록에 없는 확장자는 여전히
    `--loader:.ext=type` 명시가 필요**하다.
- **`--asset-inline-limit=<bytes>`** (기본 `4096`) — 이 크기 **이하** 자산은 별도 파일 대신
  data URL 로 인라인. `0` = 인라인 끔(항상 파일). Vite `assetsInlineLimit` 상당,
  config/JS API 키는 `assetInlineLimit`.
  - **확장자 기본 테이블로 `file` 이 된 자산에만 적용**된다. `--loader:.png=file` 처럼 **명시**
    지정한 로더는 인라인하지 않는다 (명시 의도가 암묵 기본값을 이긴다).
  - `copy` 로더와 RN asset_registry 모드도 인라인 제외 — AssetRegistry 는 파일 경로 +
    `@2x`/`@3x` scale variant 를 전제로 동작한다.
- `@2x` / `@3x` scale variant 자동 감지 + emit (`@0.75x`, `@1.5x` 도 포함)
- Metro AssetRegistry 호환 출력 (`--platform=react-native`)

### Vite 식 query-suffix import (#4467)

specifier 뒤에 붙는 query 로 **import 단위**의 로딩 방식을 고른다 (`--loader` 는 확장자 단위).
예전엔 `ZNTC0100 Cannot resolve module` 로 실패했다.

| suffix | 동작 |
| --- | --- |
| `?raw` | 파일 내용을 문자열로 인라인 (`text` 로더) |
| `?url` | 자산으로 방출하고 URL 문자열 export. **`--asset-inline-limit` 무시** — 사용자가 URL 을 명시 요청한 것이므로 4KB 미만이어도 data URL 이 되지 않고 파일로 나온다 |
| `?inline` | data URL 로 인라인 (`dataurl` 로더). 크기와 무관하게 항상 인라인 |
| `?worker` / `?sharedworker` | Worker 생성 함수를 default export — `new W()` 로 Worker 를 만든다 |

```js
import txt from "./data.txt?raw";      // "hello raw content"
import u   from "./icon.png?url";      // "./icon-a1b2c3d4.png"
import i   from "./icon.png?inline";   // "data:image/png;base64,..."
import W   from "./x.worker.js?worker";
const w = new W();
```

- **같은 파일도 query 마다 다른 모듈**이다 — `x.png` 는 자산, `x.png?raw` 는 문자열. 둘 다
  import 하면 각각 나온다 (모듈 경로가 dedup 키).
- `?worker` 는 표준 worker 패턴(`new Worker(new URL(f, import.meta.url), {type:"module"})`)을
  **합성**해 기존 worker 기계를 재사용한다. 별도 청크로 빌드되고 URL 이 최종 파일명으로 재작성된다.
- `?vue&type=style&lang.css` 같은 **알려지지 않은 query 는 건드리지 않는다** — 플러그인이 가상
  경로로 처리하는 기존 관용구다.
- 표준 대체도 동작한다: `?raw` ≈ `with { type: "text" }`, `?url` ≈ `new URL(f, import.meta.url).href`,
  `?worker` ≈ `new Worker(new URL(f, import.meta.url), {type:"module"})`.

### `import … with { type }`

```js
import text from "./data.txt" with { type: "text" };    // 문자열
import bytes from "./data.bin" with { type: "bytes" };  // Uint8Array
import json from "./data.config" with { type: "json" }; // JSON 값
import sheet from "./theme.css" with { type: "css" };   // CSSStyleSheet
document.adoptedStyleSheets.push(sheet);
```

- `type` 은 확장자나 `--loader` 보다 우선한다. `import()` 와 `export … from` 에서도 같다.
  같은 파일을 여러 방식으로 읽으면 각각 다른 모듈이다.
- `type: "css"` 로 가져온 CSS는 페이지에 자동으로 적용되지 않는다. 이런 스타일시트는 자기 파일의
  위치를 모르므로 상대 `url()` 과 `@import` 를 쓰면 빌드 오류다.

### `new URL(파일, import.meta.url)`

```js
const logo = new URL("./logo.svg", import.meta.url); // 파일을 내보내고 그 주소를 가리킨다
```

- 가리키는 파일은 `?url` 처럼 크기와 상관없이 항상 파일로 나온다. 이름은 `--asset-names`, 주소는
  `--public-path` 를 따른다.
- 스크립트도 변환 없이 그대로 복사한다. 번들로 만들어야 하는 스크립트는 `new Worker(new URL(…))` 처럼
  바로 넘긴다.
- 폴더(`./`, `./assets/`), 다른 사이트의 주소, `/` 로 시작하는 주소는 건드리지 않는다. 변수가 들어간
  주소는 찾지 않는다.
- 파일이 없으면 경고하고 주소를 그대로 둔다.

### `import defer`

실행을 미루지 않는다. 번들에 넣으면 모듈이 바로 실행되고, 그 위치를 경고로 알린다.

상세: [docs/BUNDLER.md](./BUNDLER.md)

### Crash report

panic 발생 시 Bun 스타일 crash report 출력 — repro 정보 + GitHub 레포 링크.

### Profile (파이프라인 타이밍)

파이프라인 phase 별 소요시간 측정. CLI/NAPI/env 동일 인터페이스.

```bash
# 전체 phase (table)
zntc input.ts --profile=all

# 특정 phase 만
zntc bundle entry.ts --profile=parse,transform

# JSON 출력 (스크립트 용)
zntc bundle entry.ts --profile=all --profile-format=json

# phase 격리 실행 (debug: 지정 phase 이후 skip)
zntc input.ts --stop-after=parse --profile=parse

# 반복 측정 + 통계 (oxc/swc 에도 없는 CLI 벤치마크)
zntc bench --phase=parse ./src/App.tsx --iterations=100
zntc bench --phase=parse ./src/App.tsx --compare=./baseline.json
```

NAPI:

```ts
await build({ ..., profile: ["parse", "transform"], profileLevel: "detailed" });
benchmark({ file: "./App.tsx", phases: ["parse"], iterations: 100 });
```

상세: [docs/DEBUG.md](./DEBUG.md) § Profile & Benchmark.

### 모듈마다 파일 하나

`--preserve-modules`는 원본의 폴더 구조 그대로 모듈마다 파일을 하나씩 낸다.

```bash
# src/index.js, src/button/index.js → dist/index.js, dist/button/index.js
zntc --bundle src/index.js --preserve-modules --outdir dist

# 의존성이 함께 나오면 모두가 속한 폴더가 기준이다 → dist/src/index.js, dist/node_modules/dep/index.js
# 엔트리를 dist/index.js 에 두려면 기준 폴더를 정한다 → dist/index.js, dist/node_modules/dep/index.js
zntc --bundle src/index.js --preserve-modules --preserve-modules-root=src --outdir dist
```

기준은 `--preserve-modules-root`이고, 없거나 그 밖의 파일이면 출력에 들어간 모든 파일이 함께 속한 가장 안쪽 폴더다.
패키지의 `exports`가 출력 파일을 가리킨다면 `--preserve-modules-root`를 적어 두는 편이 좋다. 의존성이 하나 늘어도 엔트리의
자리가 바뀌지 않는다.

### 이름이 겹치는 출력 파일

두 파일이 같은 이름으로 나오게 되면 빌드 오류 `ZNTC0207`이고 아무것도 쓰지 않는다. 오류에는 출력 이름과 원본 파일들, 고치는
방법이 나온다. `--preserve-modules`에서는 `a.js`와 `a.ts`처럼 확장자만 다를 때, 그리고 `--preserve-modules-root` 아래의
파일과 밖의 파일이 같은 이름이 될 때 겹친다. `--entry-names`, `--chunk-names`, `--asset-names`에서 `[hash]`를 뺐다면 다시
넣는다.

### Metafile

`--metafile=meta.json`(API 는 `metafile: true`)은 어떤 파일이 들어가 어떤 파일이 나왔는지 JSON 으로 적는다. `inputs` 와
`outputs` 의 경로는 모두 명령을 실행한 폴더에서 시작한다. `src/index.ts`, `../shared/a.ts`, `dist/index.js` 처럼 적히므로
다른 컴퓨터에서 만든 결과와도 비교할 수 있다. 플러그인이 만든 모듈처럼 파일이 아닌 것은 원래 이름 그대로다.

### Resolver Conditions

`package.json` `exports` 조건에 사용자 조건을 추가한다. 플랫폼 기본 조건은 유지되고,
사용자 조건은 기본 조건 뒤에 병합된다. 실제 선택 순서는 Node/esbuild처럼 `exports` 객체의
키 순서를 따른다.

```bash
zntc --bundle src/index.ts --conditions=development,react-native
```

JSON 문법이 틀렸거나 읽을 수 없는 `package.json`은 없는 파일로 보고 계속하되, 파일 이름과 줄·칸을
알린다. 그 패키지를 가져오지 못했으면 오류, 나머지는 경고다.

### Tokenizer Debug Output

네이티브 scanner의 토큰 스트림을 출력한다. 기본은 사람이 읽는 text, `json`은 snapshot이나
도구 연동용이다.

```bash
zntc src/input.ts --tokenize
zntc src/input.ts --tokenize --tokenize-format=json
```

### Class heritage direct eval and legacy targets (ZNTC1512)

Class heritage expressions run in strict mode even inside a sloppy CommonJS
file. When a target requires class lowering (for example `es5`), a potential
direct `eval(...)` in that expression cannot be moved into its sloppy enclosing
evaluation context without changing JavaScript behavior. ZNTC reports
`ZNTC1512` before editing or publishing output. `transpile`, `buildSync`, and
`build` reject; existing output files remain unchanged.

This is an explicit target limitation, not successful execution of the source.
Use a target retaining native classes or an already strict enclosing context.
Indirect `(0, eval)(...)`, optional `eval?.(...)`, and calls inside nested
functions or methods are outside this particular diagnostic. The check follows
syntax roles rather than selecting bindings by their names: a local binding
named `eval` may itself hold the intrinsic eval function. Native-class targets
keep their original runtime behavior.
