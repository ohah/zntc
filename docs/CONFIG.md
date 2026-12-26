# Configuration

ZNTC 의 설정 시스템 — `zntc.config.{ts,js,json}`, `tsconfig.json`, `.env`, CLI flag, 함수형 config 의 우선순위 / 머지 / 차이점 정리.

## 우선순위 흐름

```
사용자 CLI flag           ─┐  (가장 우선)
                            │
zntc.config.{ts,js,json}    ─┤
                            │
.env / .env.{mode} 파일    ─┤  (define 자동 주입)
                            │
--tsconfig-raw JSON        ─┤
                            │
tsconfig.json              ─┤
                            │
ZNTC defaults               ─┘  (최후 fallback)
```

CLI > config > `--tsconfig-raw` > tsconfig file > defaults. 같은 옵션이 여러 곳에 정의되면 위쪽이 이긴다.

## 옵션별 source 매핑

| 옵션                                                    |                CLI flag                 |          zntc.config           |         tsconfig          | 비고                                                                                                                                                                                                             |
| ------------------------------------------------------- | :-------------------------------------: | :----------------------------: | :-----------------------: | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `entryPoints`                                           |               positional                |               ✅               |            ❌             | CLI 가 비어있으면 config 사용                                                                                                                                                                                    |
| `outdir` / `outfile`                                    |             `--outdir` `-o`             |               ✅               |            ❌             | scalar override                                                                                                                                                                                                  |
| `allowOverwrite`                                        |           `--allow-overwrite`           |               ✅               |            ❌             | 기본 false; 입력=출력 덮어쓰기 명시 허용                                                                                                                                                                         |
| `format`                                                |             `--format=esm`              |               ✅               |            ❌             | esm/cjs/iife/umd/amd. `format`을 쓰지 않으면 출력 파일의 확장자를 따르고(`.mjs`는 `esm`, `.cjs`는 `cjs`), 그 밖에는 `esm`이다. 파일이 하나인 React Native 번들만 `iife`다.                                       |
| `platform`                                              |            `--platform=node`            |               ✅               |            ❌             | node/browser/react-native                                                                                                                                                                                        |
| `rnVersion`                                             |           `--rn-version=0.80`           |               ✅               |            ❌             | RN 버전 타겟. `platform: "react-native"` 함의 + RN 문서 기준 버전별 다운레벨(blunt 프리셋 대신). `"0.80"`/`">=0.74"`/`"<=0.84"`/`"==0.76"`. `node`/`neutral` 과 충돌. 자세히는 [USAGE](./USAGE.md#플랫폼-프리셋) |
| `target`                                                |            `--target=es2020`            |               ✅               |         `target`          | tsconfig fallback. ES 버전 외 엔진 매트릭스(`chrome80,safari14`)도 CLI·JS API 동일 처리 — 해석 불가 값은 에러                                                                                                    |
| `browserslist`                                          |                 (없음)                  |               ✅               |            ❌             | string / string[] Browserslist 쿼리. 지정 시 `target` 보다 우선. `platform: "react-native"` 에서는 사용 불가 (Hermes 매트릭스 강제)                                                                              |
| `runtimePolyfills`                                      |          `--runtime-polyfills`          |               ✅               |            ❌             | core-js 런타임 API 폴리필. 타겟은 Rspack/SWC식 Browserslist query                                                                                                                                                |
| `coreJs`                                                |            `--core-js=3.49`             |               ✅               |            ❌             | core-js-compat 계산에 사용할 core-js 버전                                                                                                                                                                        |
| `jsx`                                                   |            `--jsx=automatic`            |               ✅               |           `jsx`           | preserve/transform/automatic                                                                                                                                                                                     |
| `jsxFactory` / `jsxFragment`                            |                  flag                   |               ✅               |      `jsxFactory` 등      | tsconfig fallback                                                                                                                                                                                                |
| `external`                                              |            `--external:lib`             |               ✅               |            ❌             | 배열 — CLI 비어있으면 config                                                                                                                                                                                     |
| `packagesExternal`                                      |          `--packages=external`          |               ✅               |            ❌             | bare package import 전체 external, relative/absolute는 번들                                                                                                                                                      |
| `alias`                                                 |              `--alias:K=V`              |               ✅               |     tsconfig `paths`      | Object/Array 두 형태. Object 는 키 단위 CLI 머지, Array 는 build() 만 (RegExp). resolve **전** 무조건 치환                                                                                                       |
| `fallback`                                              | `--fallback:K=V` / `--fallback:K=false` |               ✅               |            ❌             | resolve **실패 시에만** 적용. webpack `resolve.fallback` 호환. `=false` 면 빈 모듈                                                                                                                               |
| `define`                                                |             `--define:K=V`              |               ✅               |            ❌             | 객체 머지: 키 단위 CLI override                                                                                                                                                                                  |
| `loader`                                                |          `--loader:.ext=type`           |               ✅               |            ❌             | 객체 머지                                                                                                                                                                                                        |
| `minify` / `minifyWhitespace` 등                        |              `--minify` 등              |               ✅               |            ❌             | boolean — CLI default(false) 시 config=true 만 적용                                                                                                                                                              |
| `sourcemap`                                             |              `--sourcemap`              |               ✅               |        `sourceMap`        | tsconfig fallback                                                                                                                                                                                                |
| `sourcesContent`                                        |        `--sources-content=false`        |               ✅               |            ❌             | default=true; CLI true 시 config=false 만 적용                                                                                                                                                                   |
| `treeShaking`                                           |                 (없음)                  |               ✅               |            ❌             | default=true                                                                                                                                                                                                     |
| `experimentalDecorators`                                |                  flag                   |               ✅               | `experimentalDecorators`  | tsconfig fallback                                                                                                                                                                                                |
| `useDefineForClassFields`                               |                  flag                   |               ✅               | `useDefineForClassFields` | default=true                                                                                                                                                                                                     |
| `verbatimModuleSyntax`                                  |       `--verbatim-module-syntax`        |               ✅               |  `verbatimModuleSyntax`   | tsconfig fallback                                                                                                                                                                                                |
| `tsconfigPath`                                          |       `-p path` `--project=path`        |               ❌               |        (자기 자신)        | tsconfig 위치 명시                                                                                                                                                                                               |
| `tsconfigRaw`                                           |         `--tsconfig-raw=<json>`         |               ✅               |        inline JSON        | 파일 기반 tsconfig보다 우선                                                                                                                                                                                      |
| `plugins`                                               |    `--plugin path` (plugins 배열만)     |               ✅               |            ❌             | concat — config plugins + `--plugin` plugins                                                                                                                                                                     |
| `banner` / `footer`                                     |            `--banner:js=` 등            |               ✅               |            ❌             | scalar                                                                                                                                                                                                           |
| `intro` / `outro`                                       |         `--intro=` / `--outro=`         |               ✅               |            ❌             | 포맷 wrapper 내부 코드 삽입                                                                                                                                                                                      |
| `entryNames` / `chunkNames` / `assetNames` / `cssNames` |                  flag                   |               ✅               |            ❌             | scalar. `entryNames` / `cssNames` default `[dir]/[name]` (sub-2 부터, breaking)                                                                                                                                  |
| `assetInlineLimit`                                      |         `--asset-inline-limit=`         |               ✅               |            ❌             | number. default `4096` — 이하 크기 asset 은 data URL 인라인, `0` = 끔                                                                                                                                            |
| `globalName`                                            |            `--global-name=`             |               ✅               |            ❌             | iife/umd 시 사용                                                                                                                                                                                                 |
| `globals`                                               |          `--global:SPEC=NAME`           |               ✅               |            ❌             | external specifier → IIFE/UMD global                                                                                                                                                                             |
| `publicPath`                                            |            `--public-path=`             |               ✅               |            ❌             | asset URL prefix                                                                                                                                                                                                 |
| `inject`                                                |             `--inject:path`             |               ✅               |            ❌             | 배열. 먼저 실행하고, 내보낸 이름을 선언 없이 쓰는 곳에 연결 ([USAGE](./USAGE.md))                                                                                                                                |
| `drop`                                                  |           `--drop=console` 등           |               ✅               |            ❌             | 배열                                                                                                                                                                                                             |
| `dropLabels`                                            |        `--drop-labels=DEV,TEST`         |               ✅               |            ❌             | 배열, CLI 값은 쉼표로 분리                                                                                                                                                                                       |
| `pure`                                                  |             `--pure:callee`             |               ✅               |            ❌             | 배열, 반복 지정                                                                                                                                                                                                  |
| `keepNames`                                             |             `--keep-names`              |               ✅               |            ❌             | boolean                                                                                                                                                                                                          |
| `shimMissingExports`                                    |        `--shim-missing-exports`         |               ✅               |            ❌             | boolean                                                                                                                                                                                                          |
| `flow`                                                  |                `--flow`                 |               ✅               |            ❌             | Flow 타입 스트리핑                                                                                                                                                                                               |
| `quotes`                                                |            `--quotes=double`            |               ✅               |            ❌             | double/single/preserve                                                                                                                                                                                           |
| `splitting`                                             |              `--splitting`              |               ✅               |            ❌             | code splitting                                                                                                                                                                                                   |
| `preserveModules` / `preserveModulesRoot`               |                  flag                   |               ✅               |            ❌             | Rollup 호환                                                                                                                                                                                                      |
| `legalComments`                                         |           `--legal-comments=`           |               ✅               |            ❌             | none/inline/eof/linked/external. default `eof` ([USAGE](./USAGE.md))                                                                                                                                             |
| `metafile`                                              |              `--metafile`               |               ✅               |            ❌             | esbuild 호환                                                                                                                                                                                                     |
| `logLevel` / `logLimit`                                 |     `--log-level=` / `--log-limit=`     |               ✅               |            ❌             | 터미널에 찍는 것만 정한다. `build()` 등의 결과에는 `errors`와 `warnings`가 항상 모두 들어 있다                                                                                                                   |
| `resolveExtensions`                                     |         `--resolve-extensions=`         |               ✅               |          (간접)           | tsconfig 의 paths 와 별개                                                                                                                                                                                        |
| `mainFields`                                            |            `--main-fields=`             |               ✅               |            ❌             | package.json field 우선순위                                                                                                                                                                                      |
| `conditions`                                            |             `--conditions=`             |               ✅               |            ❌             | package exports 사용자 조건. monorepo internal src 직접 inline 은 [Monorepo](#monorepo--source-exports-condition) 참조                                                                                           |
| `nodePaths`                                             |             `--node-paths=`             |               ✅               |            ❌             | bare specifier 추가 탐색 경로                                                                                                                                                                                    |
| `profile` / `profileLevel` / `profileFormat`            |              `--profile*`               |               ✅               |            ❌             | 디버그/성능 측정                                                                                                                                                                                                 |
| `ignoreAnnotations`                                     |         `--ignore-annotations`          |               ✅               |            ❌             | pure/sideEffects annotation 무시                                                                                                                                                                                 |
| `jsxSideEffects`                                        |          `--jsx-side-effects`           |               ✅               |            ❌             | unused JSX expression 보존                                                                                                                                                                                       |
| `manualChunks`                                          |                 (없음)                  |     ✅ (record / function)     |            ❌             | Rollup 호환. function form 은 zntc.config.{ts,js} 만                                                                                                                                                             |
| `inlineDynamicImports`                                  |       `--inline-dynamic-imports`        |               ✅               |            ❌             | Rollup 호환                                                                                                                                                                                                      |
| `import.meta.env.*`                                     |   `--define:import.meta.env.X="..."`    | (없음 — `.env` 파일 자동 로드) |            ❌             | `.env`/`.env.local`/`.env.${mode}`/`.env.${mode}.local` 4단계 머지                                                                                                                                               |

## 함수형 config 의 ConfigEnv

```ts
defineConfig(({ command, mode, env }) => ({
  format: command === 'bundle' ? 'esm' : 'cjs',
  minify: mode === 'production',
}));
```

| 필드      | 결정 규칙                                                                                                         |
| --------- | ----------------------------------------------------------------------------------------------------------------- |
| `command` | `zntc dev` / `zntc preview` / `--serve` → `"serve"`, `--watch` → `"watch"`, 그 외(`zntc build` 포함) → `"bundle"` |
| `mode`    | `--mode <name>` 명시값. 미지정 시 command 기본 (`serve`/`watch` → `"development"`, 그 외 → `"production"`)        |
| `env`     | `process.env` + `.env*` 머지 (shell env 가 `.env` 를 override — Vite/dotenv 16+ 일치)                             |

## `defineConfig` 예제

`defineConfig` 는 런타임 변환 없이 입력 객체를 그대로 반환하는 identity helper 다. 목적은
`zntc.config.{ts,js}` 에서 타입 체크와 자동완성을 얻는 것이다.

### 기본 객체 config

```ts
// zntc.config.ts
import { defineConfig } from '@zntc/core';

export default defineConfig({
  entryPoints: ['src/index.ts'],
  outfile: 'dist/index.js',
  format: 'esm',
  sourcemap: true,
});
```

### 개발 / 릴리즈 분기

```ts
// zntc.config.ts
import { defineConfig } from '@zntc/core';

export default defineConfig(({ command, mode, env }) => {
  const production = command === 'bundle' && mode === 'production';

  return {
    entryPoints: ['src/index.ts'],
    outdir: 'dist',
    format: production ? 'esm' : 'cjs',
    minify: production,
    define: {
      __APP_ENV__: JSON.stringify(env.ZNTC_APP_ENV ?? mode),
    },
  };
});
```

같은 디렉터리에 `zntc.config.production.ts` 처럼 mode 별 config 를 두면 base
`zntc.config.ts` 위에 shallow merge 된다. 배열은 concat 하지 않고 mode 파일 값이
base 값을 대체한다.

## React Native config 예제

RN 은 개발 서버와 릴리즈 번들의 관심사가 다르다. 개발 서버에는 `server.*`,
`dev: true`, client log forwarding 같은 설정이 필요하고, 릴리즈 번들은 보통
RN CLI/Gradle/Xcode 가 넘기는 `--dev false`, `--minify true`, `--bundle-output`
같은 flag 가 최종값을 결정한다. 따라서 하나의 `zntc.config.ts` 를 쓰되,
`command` / `mode` 로 dev-only 값을 좁히는 형태를 권장한다.

```ts
// zntc.config.ts
import { dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { defineConfig } from '@zntc/core';

const projectRoot = dirname(fileURLToPath(import.meta.url));

export default defineConfig(({ command, mode }) => {
  const production = command === 'bundle' && mode === 'production';

  return {
    root: projectRoot,
    // RN dev server 는 Metro 형태의 `entry` 를 읽고,
    // bundle/build 경로는 `entryPoints` 또는 CLI positional entry 를 쓴다.
    entry: 'index.js',
    entryPoints: ['index.js'],
    dev: !production,
    minify: production,
    resolver: {
      // 현재 platform suffix 뒤에 .native.* fallback 을 함께 허용한다.
      platforms: ['android', 'ios', 'native'],
    },
    transformer: {
      // @react-native/metro-config 의 RN 기본값과 맞춘다.
      inlineRequires: true,
    },
    server: {
      port: 8081,
      host: 'localhost',
      useGlobalHotkey: true,
      forwardClientLogs: true,
    },
  };
});
```

`transformer.babel` 은 기본 설정이 아니다. ZNTC 가 TS/Flow/RN preset/worklets 를
native transform 으로 처리하므로, 앱이 별도의 Babel plugin/preset 을 실제로 요구할 때만
아래처럼 추가한다.

```ts
export default defineConfig({
  transformer: {
    babel: {
      plugins: ['babel-plugin-macros'],
    },
  },
});
```

`serializer.polyfills` / `serializer.prelude` 도 빈 배열을 넣을 필요가 없다. 실제로
entry 전에 실행해야 하는 추가 모듈이 있을 때만 넣으면 preset 의 RN polyfill 뒤에
이어 붙는다.

### RN monorepo 예제

```ts
// apps/mobile/zntc.config.ts
import { createRequire } from 'node:module';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { defineConfig } from '@zntc/core';

const require = createRequire(import.meta.url);
const projectRoot = dirname(fileURLToPath(import.meta.url));
const workspaceRoot = resolve(projectRoot, '../..');

export default defineConfig(({ command, mode }) => {
  const production = command === 'bundle' && mode === 'production';

  return {
    root: projectRoot,
    entry: 'index.js',
    entryPoints: ['index.js'],
    dev: !production,
    minify: production,
    watchFolders: [workspaceRoot],
    preserveSymlinks: true,
    resolveSymlinkSiblings: true,
    resolver: {
      nodeModulesPaths: [
        resolve(projectRoot, 'node_modules'),
        resolve(workspaceRoot, 'node_modules'),
      ],
      sourceExts: ['.tsx', '.ts', '.jsx', '.js', '.mjs', '.cjs', '.json', '.svg'],
      assetExts: ['.bmp', '.gif', '.jpg', '.jpeg', '.png', '.webp', '.avif', '.ico'],
      platforms: ['android', 'ios', 'native'],
      resolveRequest(context, moduleName, platform) {
        if (moduleName === 'redux-saga') {
          // Metro config 에서도 package.json module field 를 피하려는 경우
          // 같은 방식으로 CJS entry 를 고정한다.
          const resolved = require.resolve(moduleName);
          return context.resolveRequest(context, resolved, platform);
        }

        return context.resolveRequest(context, moduleName, platform);
      },
    },
    transformer: {
      inlineRequires: true,
    },
    server: {
      port: 8081,
      host: 'localhost',
      useGlobalHotkey: true,
      forwardClientLogs: true,
    },
  };
});
```

이 예시의 `preserveSymlinks` 는 pnpm workspace 의 logical path 를 유지하고,
`resolveSymlinkSiblings` 는 symlink 된 package 의 realpath 주변 dependency 를 한 번 더
찾기 위한 fallback 이다. 둘은 서로 다른 옵션이지만 pnpm/RN monorepo 에서는 보통 함께
켠다.

## `.env` 파일 자동 로드

JS CLI와 네이티브 앱의 `build`·`dev`는 다음 파일을 순서대로 읽는다. 같은 키가 여러 파일에 있으면 나중에 읽은 값이 우선한다.

```
.env                         # 기본 — committed
.env.local                   # 로컬 override — gitignored
.env.${mode}                 # mode 별 — committed
.env.${mode}.local           # mode 별 로컬 override — gitignored (가장 우선)
```

기본 prefix `["VITE_", "ZNTC_"]` 매칭 키만 노출. `--env-prefix=NEXT_PUBLIC_,CUSTOM_` 으로 변경.

```ts
console.log(import.meta.env.VITE_API); // bundle-time 정적 치환
console.log(import.meta.env.MODE); // 자동 주입: "production"/"development"/...
console.log(import.meta.env.PROD); // mode === "production"
console.log(import.meta.env.DEV); // mode !== "production"
console.log(import.meta.env.SSR); // 항상 false (SSR 미지원)
console.log(import.meta.env.BASE_URL); // --base / publicPath 기반 URL
```

앱 빌드와 개발 서버에서 기본 URL은 `/`이다. `--base demo`와 `--base /demo/`는 모두
`/demo/`로 정규화한다. `--base .`이나 `--base ./`를 지정하면 HTML과 CSS의 자산 경로는 상대 경로가 되고
`%BASE_URL%`과 `import.meta.env.BASE_URL`은 빈 문자열이 된다.
`envToDefine`을 직접 호출하는 경우에는 전달한 URL을 그대로 사용한다.

[공개 API](../packages/core/index.ts)의 `loadEnv(mode, envDir, prefixes?)`는 파일 값만 반환한다.
`prefixes`는 문자열 또는 배열이다. 빈 배열은 모든 키를 제외하고 빈 문자열은 모든 키를 허용하므로 클라이언트 번들에는 주의해서 사용한다.
`loadEnv`와 `envToDefine`은 동기 함수이며 첫 호출에서 다른 네이티브 API와 같은 N-API 모듈을 초기화한다.
`@zntc/core`를 가져오기만 하면 모듈을 로드하지 않는다. 직접 빌드한 애드온을 쓰려면 첫 호출 전에 `init(addonPath)`를 호출한다.

CLI와 앱 빌드는 파일에 선언되고 접두사 필터를 통과한 키에 한해 셸 값을 우선한다.
빈 문자열도 유효한 값이다. 셸에만 있는 키는 `import.meta.env`에 추가되지 않는다.
함수형 설정의 `env`에는 호스트의 `process.env`도 포함된다. 명시한 `define`은 자동 치환보다 우선한다.
앱의 `%KEY%`는 JS와 같은 환경 값을 쓴다. 웹 템플릿의 `<%= ZNTC_KEY %>`는 같은 파일에서 읽은 `ZNTC_` 값만 사용한다.

워크스페이스에서는 루트 환경을 먼저 읽고 선택한 패키지 디렉터리의 값을 그 위에 합친다.
예를 들어 루트의 `.env.production`과 패키지의 `.env`가 같은 키를 선언하면 패키지 값이 우선한다.
`--env-dir`을 지정하면 실행 디렉터리를 기준으로 해석한 한 곳만 사용한다.
루트와 패키지의 기본 설정에는 각각 같은 디렉터리의 모드별 설정을 병합한다.
선택한 패키지의 설정 파일과 환경 파일은 출력 덮어쓰기 및 `--clean` 보호 대상이다.

## tsconfig 통합

- `compilerOptions.target/jsx/jsxFactory/jsxFragment/jsxImportSource/experimentalDecorators/useDefineForClassFields/verbatimModuleSyntax/sourceMap` — config 미지정 시 tsconfig 값 사용.
- `compilerOptions.paths` — resolver 에 주입. CLI `--alias:` 가 같은 키를 override.
  기준 폴더는 `baseUrl`, 없으면 `paths` 를 선언한 tsconfig 의 폴더다 (`extends` 로 물려받아도 같다).
  `baseUrl` 은 이 기준으로만 쓴다. `paths` 없이 `baseUrl` 만으로 bare import 를 찾지는 않는다.
  `paths` 는 **상대가 아닌 specifier** (`@app/x`, `lib`, `/@/x`) 에만 적용된다. `./x` · `../x` 는
  언제나 파일 기준 상대 해석이며 `paths` 를 타지 않는다 (tsc·esbuild 동일).
  ⚠️ 그래서 상대 키(`"./legacy"`)는 **매칭될 수 없고 조용히 무시된다** — 진단이 나가지 않으므로,
  그런 키가 있으면 의도한 재지정이 적용되지 않는다는 점을 직접 확인해야 한다.
  ⚠️ 현재 `paths` 는 **모든 importer** 에 적용된다 — `node_modules` 안의 의존 패키지 소스도
  포함이다. catch-all(`"*"`) 매핑을 쓰면 의존 패키지의 bare import 가 앱 소스로 해석될 수 있다
  (tsc·esbuild 는 그 tsconfig 의 program 밖 파일에 적용하지 않는다). 범위 제한은 #4607 참고.
  키가 여럿 매칭되면 **가장 구체적인 것 하나**만 쓴다: exact 키 > 최장 `*` 앞 prefix > 최장 suffix.
  선언 순서는 영향을 주지 않는다.
- `extends` — 문자열이나 배열. TypeScript 와 같은 규칙으로 찾고 합친다.
  배열은 뒤에 적은 설정이 앞의 설정을 덮어쓰고, 파일 자신의 값이 마지막에 적용된다.
  `./base` 처럼 `.json` 을 생략할 수 있다. 패키지 이름이면 가까운 `node_modules` 부터 위로 올라가며
  찾고, `exports`, 적힌 파일, `package.json` 의 `tsconfig` 필드, 패키지의 `tsconfig.json` 순서로 본다.
  물려받은 `paths` · `baseUrl` · `outDir` 은 그 값을 선언한 파일의 폴더가 기준이고, 값이 `${configDir}` 로
  시작하면 실제로 고른 tsconfig 의 폴더로 바뀐다.
  찾을 수 없거나 JSON 이 잘못됐거나 서로를 참조하는 설정은 건너뛰고, 그 이름을 경고로 알린다.
  `--tsconfig-raw` 의 `extends` 는 기준 폴더가 없어 읽지 않는다.
- `--tsconfig-raw=<json>` 이 있으면 파일 기반 `-p path` / `--project=path` 및 자동 탐색보다 우선한다.
- `-p path` / `--project=path` 로 명시 지정. 미지정 시 entry 가 있는 폴더부터 위로 올라가며 처음 나오는
  `tsconfig.json` 을 쓴다. entry 를 상대 경로로 적어도 같다.

## conflict 케이스 (실측 예시)

### 1. `format` — CLI override

```bash
# zntc.config.json: { "format": "iife", "globalName": "MyLib" }
# CLI 가 명시:
zntc --bundle --format=esm entry.ts
# → format=esm 적용 (CLI 우선). globalName 은 config 그대로 — 단 esm 에서는 무시.
```

### 2. `define` — 객체 키 단위 override

```ts
// zntc.config.ts
export default defineConfig({
  define: {
    __VER__: '"v1.0"',
    __BUILD__: '"production"',
  },
});
```

```bash
zntc --bundle --define:__BUILD__='"staging"' entry.ts
# → __VER__: "v1.0" (config 그대로), __BUILD__: "staging" (CLI override)
```

### 3. `boolean` 머지의 비대칭

```json
// zntc.config.json
{ "minify": true, "sourcesContent": false }
```

```bash
# CLI default 그대로 (--minify 안 줌, --sources-content 안 줌):
zntc --bundle entry.ts
# → minify=true (default false → config true 적용)
#    sourcesContent=false (default true → config false 적용)
```

주의: CLI 가 default 값을 명시적으로 줬는지 (예: `--no-minify`) 구분하지 못한다. `boolean default=false → config true 가 적용 / default=true → config false 가 적용` 의 비대칭 머지. 정밀 제어는 함수형 config 의 `command/mode` 분기로.

### 4. `external` — 배열 정책

```json
// zntc.config.json
{ "external": ["node:fs", "node:path"] }
```

```bash
zntc --bundle entry.ts                              # → ["node:fs", "node:path"] (config)
zntc --bundle --external=react entry.ts             # → ["react"] (CLI 가 비어있지 않으면 CLI 만 사용 — concat 안 함)
```

위 "CLI 비어있지 않으면 CLI 만 사용(replace)" 정책은 실사용 진입점인 **npm CLI(`packages/core/bin/zntc.mjs`, ARRAY_KEYS 머지)** 기준이다.

> **알려진 불일치 (2026-06-15)**: Zig 독립 바이너리(`zig-out/bin/zntc`)의 `applyZntcConfigJson` 은 config 의 `external`/`alias` 배열을 먼저 `external_list` 에 append 한 뒤 CLI flag 도 같은 리스트에 append 하므로 **concat** 으로 동작한다 (위 예시는 `["node:fs", "node:path", "react"]`). 실사용자는 npm CLI 를 쓰므로 영향은 제한적이지만, Zig CLI 를 직접 쓰는 경우 동작이 다르다.

`packagesExternal`은 esbuild 호환 `--packages=external`과 동일하게 모든 bare package import를 external 처리한다. `./local`, `../local`, `/abs/local` 같은 relative/absolute import는 계속 번들 대상이다.

### 5. `tsconfig` + `zntc.config` + CLI 3-way (jsx)

```json
// tsconfig.json
{ "compilerOptions": { "jsx": "preserve" } }
```

```ts
// zntc.config.ts
export default defineConfig({ jsx: 'automatic' });
```

```bash
zntc --bundle --jsx=transform App.tsx
# → jsx=transform (CLI 우선). config 의 automatic / tsconfig 의 preserve 모두 무시.
```

### 6. `.env` shell override

```env
# .env
VITE_HOST=production-default.example.com
```

```bash
VITE_HOST=staging.example.com zntc --bundle entry.ts
# → import.meta.env.VITE_HOST = "staging.example.com" (shell 우선)
# → CI / 컨테이너 환경에서 .env 수정 없이 override 가능.
```

### 7. `--config <path>` 명시 vs 자동 탐색

```bash
zntc --bundle --config ./configs/prod.config.ts entry.ts
# → 자동 탐색 우회 (cwd 의 zntc.config.* 무시).
# → 함수형 config 의 command='bundle', mode 는 --mode 또는 default.
```

### 8. `alias` 와 `fallback` — Node 빌트인 폴리필 / 강제 매핑

webpack `resolve.alias` / `resolve.fallback` 와 동일 시맨틱.

```ts
// zntc.config.ts — Node 라이브러리를 브라우저에서 쓸 때
export default defineConfig({
  platform: 'browser',
  alias: {
    // resolve **전 무조건** 치환. 실제 패키지 설치 여부 무시.
    // 예: axios 1.15+ 처럼 fully-specified 를 강제하는 ESM 라이브러리에서
    //     'process/browser' (확장자 없음) 를 강제로 특정 파일에 매핑.
    'process/browser': './node_modules/process/browser.js',
  },
  fallback: {
    // 일반 해석이 **실패할 때만** 적용. 실제 패키지가 있으면 그쪽 우선.
    fs: false, // → 빈 모듈
    crypto: 'crypto-browserify', // → npm 패키지로 polyfill
    stream: 'stream-browserify',
  },
});
```

CLI 도 동일:

```bash
zntc bundle entry.ts --platform=browser \
  --alias:process/browser=./node_modules/process/browser.js \
  --fallback:fs=false \
  --fallback:crypto=crypto-browserify
```

#### `alias` 의 두 형태 (Object vs Array)

`alias` 는 esbuild / Vite 호환을 위해 두 형태를 허용한다 — `Record<string, string>` 또는 `Array<{ find: string | RegExp; replacement: string }>`.

```ts
import path from 'node:path';

// 1. Object 형태 (esbuild 호환): exact + prefix 매칭. 정해진 specifier 만 치환.
//    패키지 → 패키지 매핑은 지정자 그대로 쓴다 (`react/hooks` → `preact/compat/hooks`).
defineConfig({
  alias: { react: 'preact/compat' },
});

// 디렉토리를 가리킬 때는 **절대경로**를 쓴다 (아래 권장 사항 참고).
defineConfig({
  alias: { '@': path.resolve('src') },
});

// 2. Array 형태 (Vite `resolve.alias`): RegExp find 지원. 매칭 순서대로 첫 번째 적용.
//    `find` 가 string 이면 prefix, RegExp 이면 host runtime 매칭 + `replacement` 치환.
defineConfig({
  alias: [
    { find: /^@\//, replacement: `${path.resolve('src')}/` },
    { find: '~components', replacement: path.resolve('src/components') },
  ],
});
```

#### 권장 — 디렉토리 alias 의 target 은 절대경로로

`alias` 의 target 이 디렉토리를 가리킬 때는 **절대경로를 쓴다.** 주요 번들러가 모두 같은
관례이고, 상대경로의 기준점 차이에서 오는 모호함이 사라진다.

|                                 | 표준 예제                                          |
| ------------------------------- | -------------------------------------------------- |
| Vite                            | `fileURLToPath(new URL('./src', import.meta.url))` |
| webpack                         | `path.resolve(__dirname, 'src')`                   |
| esbuild                         | `path.resolve(process.cwd(), 'src')`               |
| Rollup (`@rollup/plugin-alias`) | `path.resolve(dirname, 'src')`                     |
| **ZNTC**                        | `path.resolve('src')`                              |

번들러 alias 만 맞추면 IDE·타입 검사가 모듈을 못 찾으므로 `tsconfig.json` 도 함께 맞춘다.

```json
{ "compilerOptions": { "baseUrl": ".", "paths": { "@/*": ["src/*"] } } }
```

| 형태                              | 매칭                                | RegExp | `buildSync` |       `zntc.config.json`        |
| --------------------------------- | ----------------------------------- | :----: | :---------: | :-----------------------------: |
| Object (`Record<string, string>`) | exact + prefix                      |   ❌   |     ✅      |               ✅                |
| Array (`{ find, replacement }[]`) | string=prefix / RegExp=host runtime |   ✅   |     ✅      | ❌ (JSON 은 RegExp 직렬화 불가) |

Array 형태는 host runtime 의 RegExp 매칭에 위임한다. `replacement` 가 **디렉토리**를 가리키면
치환 뒤 확장자·index 해석이 한 번 더 필요한데(`@rollup/plugin-alias` 가 `this.resolve()` 로
하는 것과 같다), #4649 에서 sync 경로에도 그 native resolver 를 주입해 `build()` · `buildSync()` ·
app 빌드(`zntc build .` / `zntc dev .`) 모두에서 동작한다.

JSON config 는 RegExp 직렬화가 없으므로 Array 형태는 `zntc.config.{ts,js}` 에서만 의미 있다.

> **app 빌드의 `alias`** 는 #4649 에서 배선됐다. 그 전에는 `AppBuildOptions` 에 `alias` 필드
> 자체가 없어 config 의 alias 가 조용히 사라졌다.

차이 요약:

| 옵션       | 적용 시점           | 매칭           | 실제 패키지 우선? | 빈 모듈 처리                  |
| ---------- | ------------------- | -------------- | ----------------- | ----------------------------- |
| `alias`    | resolve **전 항상** | exact + prefix | ❌ — alias 우선   | ❌ (빈 모듈 → blockList 사용) |
| `fallback` | resolve **실패 시** | exact only     | ✅ — 실패 시에만  | ✅ (`=false`)                 |

#### ⚠️ target 이 상대 경로일 때의 기준

`alias` / `fallback` 의 **target** 이 `./x` 처럼 상대 경로면, 그 **import 를 한 파일** 기준으로
해석된다 (webpack `resolve.alias` / rolldown `resolve.alias` 와 동일). 즉 같은 매핑이라도
어느 파일이 import 했느냐에 따라 다른 파일로 가거나 해석에 실패한다:

```
src/index.ts         + './shims/x.js' → src/shims/x.js               ✅
src/deep/util.ts     + './shims/x.js' → src/deep/shims/x.js          ❌ 없음
node_modules/d/a.js  + './shims/x.js' → node_modules/d/shims/x.js    ❌ 없음
```

`fallback` 은 주로 **의존 패키지 깊은 곳**의 `require('crypto')` 를 잡으려고 쓰므로, 상대 경로
target 은 사실상 쓸 수 없다. **절대 경로나 패키지 이름을 쓰는 것을 권장한다** (webpack 예제가
언제나 `path.resolve(__dirname, ...)` 를 쓰는 이유와 같다):

```ts
import { fileURLToPath } from 'node:url';

fallback: {
  crypto: 'crypto-browserify',                          // ✅ 패키지 이름
  buffer: fileURLToPath(new URL('./shims/buffer.js', import.meta.url)),  // ✅ 절대 경로
  stream: './shims/stream.js',                          // ⚠️ importer 기준 — 권장하지 않음
}
```

⚠️ **지정한 target 이 해석되지 않아도 진단이 안 나갈 수 있다.** `platform: 'browser'` 에서 Node
빌트인 이름(`crypto`·`stream` 등)은 해석 실패 시 빈 모듈로 대체되는데, `fallback` 의 주 용도가
바로 그 빌트인이라 shim 이 없어도 `exit 0` 으로 나가고 런타임에 undefined 로 죽는다.
target 오타·미설치를 빌드 타임에 잡고 싶다면 지금은 산출물을 직접 확인해야 한다 — #4606.

## Monorepo — `source` exports condition

monorepo 안에서 internal package 끼리 import 할 때, 기본 동작은 **package.json `main` / `exports.import` 따라 dist 를 inline bundle**. 즉 의존 package 의 `dist/` 를 먼저 빌드해야 하고, dist 가 stale 이면 옛 코드가 박혀버린다 (build order + stale 위험).

ZNTC 는 producer 의 src 를 직접 inline 하기 위해 **`source` exports condition** 을 지원한다 (parcel / microbundle / preconstruct 와 동일 패턴).

### 설정

producer package 가 자기 src 위치를 선언:

```jsonc
// packages/server/package.json
{
  "source": "./src/index.ts",
  "main": "./dist/index.js",
  "exports": {
    ".": {
      "source": "./src/index.ts",
      "import": "./dist/index.js",
      "types": "./dist/index.d.ts",
    },
  },
}
```

consumer 의 빌드 명령에 `--conditions=source` 추가:

```jsonc
// packages/web/package.json
"build:bundle": "node ../core/bin/zntc.mjs --bundle src/index.ts --outfile dist/index.js --conditions=source --external @zntc/core ..."
```

→ ZNTC 가 `import '@zntc/server'` 만나면 `./src/index.ts` 직접 따라가서 inline. server 의 dist 가 stale 이거나 없어도 무관.

외부 npm 사용자에겐 `source` condition 이 켜지지 않으니 그대로 dist 사용 — monorepo 내부에서만 전환된다.

> 최상위 `"source": "./src/index.ts"` 필드는 ZNTC bundler 가 직접 읽지 않는다 (`exports.source` 만 사용). parcel / microbundle 등 외부 도구 호환을 위해 함께 두는 관행.

### resolver 우선순위

```
1. alias (--alias / build({ alias })) — 명시 override, 항상 우선
2. tsconfig paths — 상대가 아닌 specifier + tsconfig 가 커버하는 파일에만
3. package.json exports (--conditions=source 면 source 먼저 매치)
4. exports.import / main (default)
```

esbuild / Vite / Rollup 과 동일 순서. `alias` 는 fork / vendor escape hatch 로만 권장.
2 의 적용 조건은 위 "tsconfig 통합" 절 참조 — `./x` 같은 상대 import 는 이 단계를 건너뛴다.

### IDE / TS 체커는 여전히 dist 를 본다

bundler 가 src 를 inline 해도 TS `tsc` 와 IDE 는 producer 의 `dist/*.d.ts` 를 따라간다. server src 만 고치고 dist rebuild 를 안 한 상태에서 web/RN 빌드는 새 코드를 inline 하지만, IDE/TS 체커는 옛 타입을 표시한다. 이를 해소하려면 TypeScript Project References (`composite: true` + `references`) 로 cross-package 타입 체크를 묶는 별도 작업이 필요하다 (이번 변경 scope 외).

### 다른 번들러 비교

| 번들러   | 방식                         | 빌드 순서 필요? | stale 위험       |
| -------- | ---------------------------- | --------------- | ---------------- |
| esbuild  | dist (또는 monorepo 미사용)  | yes             | 있음             |
| swc/oxc  | turbo + dist                 | yes             | turbo cache 완화 |
| Rollup   | `@rollup/plugin-alias` → src | no              | 없음             |
| Vite     | `resolve.alias` → src        | no              | 없음             |
| Parcel   | `source` exports condition   | no              | 없음             |
| **ZNTC** | `source` exports condition   | **no**          | **없음**         |

## package.json field / exports condition 우선순위

dual-package (CJS + ESM 동시 출시) 라이브러리에서 ZNTC 가 어떤 entry 를 따라가는지.

### main fields

기본값 (`--main-fields` 미지정 시) — `--platform` 별로 다르다 (`src/bundler/domain/dependency/resolve_cache.zig` `defaultMainFieldsFor`):

```
node / neutral : "module" → "main"            (ESM 우선)
browser        : "browser" → "module" → "main"
react-native   : "react-native" → "browser" → "main"
```

코드: `src/bundler/domain/dependency/resolve_cache.zig` `defaultMainFieldsFor` + `resolver.zig` `resolveByMainFields`. `--main-fields=main,module` 처럼 명시 override 가능 (override 시에는 platform 분기 없이 지정한 목록 그대로 사용).

### exports conditions

기본값:

| 플랫폼         | `import` / `import()`                 | `require()`                            |
| -------------- | ------------------------------------- | -------------------------------------- |
| `browser`      | `browser` `import` `module` `default` | `require` `browser` `module` `default` |
| `node`         | `node` `import` `module` `default`    | `require` `node` `default`             |
| `neutral`      | `import` `module` `default`           | `require` `module` `default`           |
| `react-native` | `react-native` `import` `default`     | `react-native` `require` `default`     |

표의 순서는 뜻이 없다. 패키지의 `exports` 에 먼저 적힌 조건이 이긴다. `browser` 와 `neutral` 에서는 `module` 이 양쪽에 있으므로, `module` 이 있는 패키지는 `import` 와 `require()` 가 같은 파일을 가져와 한 벌만 들어간다. 이때 `require('x')` 는 ES 모듈의 namespace 를 주므로 기본값은 `require('x').default` 에 있다.

코드: `src/bundler/domain/dependency/resolve_cache.zig` `baseConditionsFor`. `--conditions=source,...` 로 추가 condition 만 받고, `module` 등 기본값을 자동 제거하지 않는다 (esbuild 의 "커스텀 조건 시 module 자동 제거" 함정 회피 — `DECISIONS.md` D064).

### platform=node 에서도 ESM 우선 — esbuild 와 차이

esbuild `--platform=node` 는 `main_fields=main,module` + `conditions=node,require,...` 로 잡혀서 **CJS 경로**를 우선한다. ZNTC 의 `node`/`neutral` 기본 main fields 는 `module` → `main` 이므로 `--platform=node` 빌드도 ESM 경로를 먼저 시도한다. (`browser`/`react-native` 는 각각 `browser`/`react-native` 필드를 앞에 두지만, 둘 다 `module`/CJS-only 보다 dual-package ESM 진입을 막지는 않는다.)

**효과**: fp-ts (2.16.x), lodash-es, effect 등 dual-package 라이브러리에서 ESM (`es6/`, `esm/`) 경로로 진입 → cross-module dead code elimination 이 깊게 들어가 esbuild 대비 번들 크기가 크게 줄어든다.

예) fp-ts `pipe(some(1), map(n => n + 1), getOrElse(() => 0))`:

- esbuild `--platform=node`: `lib/Option.js` (CJS) → 17개 typeclass 모듈 keep → 70KB
- ZNTC `--platform=node`: `es6/Option.js` (ESM) → 4개 모듈만 keep → 2.4KB

**주의**: 일부 라이브러리는 CJS 와 ESM 빌드의 동작이 미세하게 다를 수 있다 (특히 `__esModule` interop, default export 처리). esbuild 에서 마이그레이션 중 동작 차이가 의심되면 `--main-fields=main,module` 로 명시해 esbuild 정책에 맞출 수 있다.

## 다른 번들러와의 차이

### Vite

- ZNTC: `defineConfig(fn | obj)` 동일.
- ZNTC: `--mode` / `--config <path>` 동일.
- ZNTC: `.env*` 4단계 우선순위 동일. prefix default 만 차이 (Vite `["VITE_"]`, ZNTC `["VITE_", "ZNTC_"]`).
- ZNTC: `import.meta.env.MODE/PROD/DEV/SSR/BASE_URL` 자동 주입 동일.
- ZNTC: `defineConfig(({ command }))` 의 command 값이 다름 — Vite 는 `"build"|"serve"`, ZNTC 는 `"bundle"|"serve"|"watch"`. 앱 빌더의 `zntc build` 도 config 관점에서는 `"bundle"` 이다.

### esbuild

- esbuild: `zntc.config.*` 같은 명시 config 파일 미지원 (JS API 만). ZNTC 는 양쪽.
- esbuild: tsconfig 통합 (paths/jsx) 동일.
- esbuild: `define` / `external` / `alias` 의미 동일. 에러 메시지·flag 형식만 차이.

### Rolldown

- Rolldown: `rolldown.config.{ts,js}` + `defineConfig`. ZNTC 와 거의 동일.
- Rolldown: 함수형 config 미지원 (객체 only). ZNTC 는 양쪽.
- Rolldown: `manualChunks` 의 record / function form 동일.

## 디버깅

### 어떤 config 가 실제로 적용됐는지

- `zntc dev <entry> --platform=react-native`는 entry가 속한 앱의 설정과 `.env`를 읽는다. entry가 있는 폴더부터 현재 폴더까지 올라가며 `zntc.config.*`나 `package.json`이 처음 나오는 폴더다. `--rn-project-root`를 주면 그 폴더다.
- 자동 탐색: `findConfigPath(cwd)` 가 가장 위 우선순위 매치를 반환. 우선순위는 `.ts > .mts > .cts > .mjs > .js > .cjs > .json`.
- JS CLI는 번들을 감시하거나 서빙할 때 선택한 설정 파일, 재귀적으로 읽은 `extends` 파일, `--plugin` 파일, 이 파일들이 import하는 로컬 모듈과 해당 모드의 `.env` 후보를 추적한다. 이 파일들은 번들 결과로 덮어쓰거나 `--clean`으로 지우지 않는다. 자동 탐색 중 현재 파일보다 우선순위가 높은 파일이 생기거나, 처음에 없던 `--env-dir`에 환경 파일이 생겨도 설정을 다시 읽는다.
- `--config`를 지정하면 기본 설정과 모드별 설정을 자동 탐색하지 않는다. `--no-config`에서도 환경 파일은 읽는다. 워크스페이스에서는 루트 설정과 선택한 패키지의 설정 및 상위 파일을 출력 덮어쓰기와 `--clean`에서 보호한다.
- 인라인 워크스페이스의 `extends` 경로는 워크스페이스 파일이 있는 디렉터리를 기준으로 해석한다. 웹과 React Native 개발 서버는 설정을 다시 읽을 때 기존 HMR 연결과 감시를 닫고 같은 명령으로 재시작한다.
- JS 설정이 바뀌면 `--watch-json`에 `restart`가 출력되고 새 프로세스가 빌드한 뒤 `ready`를 보낸다. 재시작할 때는 `--clean`을 다시 실행하지 않는다. 패키지 안의 모듈과 설정 코드가 `fs`로 직접 읽는 파일은 추적하지 않는다.

### typo 감지

`zntc.config.*` 와 workspace inline config 의 unknown key 는 경고로 표시된다. 가까운 known key 가 있으면 Levenshtein 기반 `did you mean?` 제안을 함께 출력한다.

## 참고 이슈

- 에픽: [#2099](https://github.com/ohah/zntc/issues/2099)
- Phase 1: #2113 / #2114 / #2115 (loader / 자동 탐색 / BuildOptions 머지)
- Phase 2-1: #2119 (함수형 config + `--config` + `--mode`)
- Phase 2-4: #2120 (`.env` 자동 로드)
- Phase 2-5: #2123 (watch hot reload)
- Phase 3-2: #2109 (typo "did you mean?" — 완료)
- Phase 3-5: #2112 (TS BuildOptions ↔ Zig TranspileOptions schema sync)
