# @zntc/core

## 0.2.0

### Breaking changes

Check native CLI module formats, output paths, plugin errors and host allowlists. See the [0.2.0 migration guide](https://github.com/ohah/zntc/blob/v0.2.0/documents/src/content/docs/guides/migration.md).

### Minor Changes

- 8ef8877: `--ascii-only` and `--quotes` (`asciiOnly`, `quotes`) now apply to bundles, including the code that the bundler adds. `asciiOnly` no longer changes the meaning of an escaped character, of a template that a tag reads, of names above U+FFFF, or of preserved JSX.
- 1c1aa88: Export the value of a CommonJS entry. ES module output of such an entry (`--format=esm`, in one file and with `--splitting`) has `export default` with its `module.exports` now, and split CommonJS output sets `module.exports`. Both had no exports.
- c6377a4: Unused calls of a function that another module marks with `@__NO_SIDE_EFFECTS__` are removed from the bundle, as long as their arguments have no side effects. They only got a comment before. The mark now also works for arrow functions, in front of `const`, and for default exports.
- 2255879: The dev and preview servers no longer answer other websites. They check the requested host, send CORS headers only to pages on the same machine, and never serve `.env` files, keys, certificates, `.git` or the zntc configuration. Allow tunnels and custom domains with `--allowed-hosts` or `server.allowedHosts`.
- bf32aff: The native command line writes an ES module when no format is given, as the npm command line, `build()` and the WebAssembly version do. It wrapped bundles for the browser in a function (`iife`) before. Load the file with `<script type="module">`, or use `--format=iife` for a classic script. React Native bundles in one file are still wrapped. `globalName` and `globals` without a format give a warning, since they have no effect in an ES module.
- f25afd4: Without a format, the extension of the output file decides: `-o out.cjs` is written as CommonJS and `-o out.mjs` as an ES module, also with `--out-extension`, `outfile` of `build()` and the new option `outfile` of `transpile()`. `out.cjs` had `import` statements before and could not run. A format that does not fit the extension gives a warning. Transpiling a file with a top-level `await` to CommonJS is an error now instead of a file that Node cannot parse. The native command line uses `format` of `zntc.config.json` for bundles, too.
- 4011d78: `zntc build` puts a hash into the names of all scripts and style sheets of the page: `main.css` is now `main-1a2b3c4d.css`, and with `--no-splitting` `bundle.js` is now `main-1a2b3c4d.js`. A server or template that names these files itself has to read the names from `index.html`.

  A style sheet that a script imports is no longer missing from the page when the page links another sheet of the same name.

- a8dd156: A plugin hook that throws now always fails the build. An error in `renderChunk`, `generateBundle`, `onAstFunction`, `onResolveContext` or a `manualChunks` function was dropped before, and the output was written without the work of the plugin. An error in `buildStart` names the plugin and its message instead of `PluginFailed` and is returned in `errors`, `buildEnd` and `closeBundle` are reported by `watch()`, too, and errors of plugins have a `stack`.
- 5e16bec: Bundles that are not built for development no longer contain `if (import.meta.hot) { … }`, nor modules that only this code imports. `import.meta.hot` is `undefined` there, unless `define` gives it another value. Single files compiled with `transpile()` keep it.
- 65c38e8: A hot update that a module does not accept goes to the modules that import it, up to those that accept it. Saving a helper that React components use updates these components and keeps their state; the page reloaded before. The modules on the way run again, after their `dispose` callbacks. The page still reloads if the change also reaches the entry without being accepted.

  The callback of `import.meta.hot.accept(callback)` is the one of the version that ran before the update, and a module accepts updates only if its newest version says so, as in Vite.

- 0c0b9df: `with { type: "text" | "bytes" | "json" | "css" }` decides how an imported file is read, before its extension and `--loader`. Until now the attribute was ignored in a bundle, so `bytes` gave a string and `css` nothing at all. `css` gives a `CSSStyleSheet` that is not applied to the page. Plugins receive the attribute as `args.with` in `onLoad`.
- 0d2ca62: `inject` / `--inject:<file>` now binds names: a module that uses a name without declaring it imports it from the injected file that exports it, also for the `React.createElement` of classic JSX. The files run before everything the entry imports, and exports nobody uses are dropped.
- 77284f1: Read JSX text and attributes as TypeScript and Babel do.
  - Spaces next to a value no longer disappear: `{first} {last}` lost its space, and in text over several lines `Hello {name}, you` became `HelloAnn, you`.
  - `title="a &amp; b"` is decoded, a backslash in an attribute is a backslash, and an attribute may contain line breaks, which used to end in a syntax error.
  - An element may be the value of an attribute without braces: `icon=<Star />`.

- df72a54: Implement all modes of `legalComments` / `--legal-comments` for JS and CSS bundles. License comments no longer vanish from bundles that are not minified: by default (`eof`) each is kept once at the end of its output file. `inline` leaves them in place, `linked` and `external` write `<output>.LEGAL.txt`. Comments starting with `//!` count as license comments too.
- b9b1867: For the platforms `browser` and `neutral`, `require('x')` now takes the `module` condition of `exports`, as `import` does. A package that is imported in one file and required in another is in the bundle once, not as an ES module and again as CommonJS. `require('vue')` alone is 240 kB instead of 645, minified.

  What changes: for a package with a `module` condition, `require('x')` gives the namespace of the ES module, so a default export is at `require('x').default`. `platform: 'node'` and `'react-native'` stay as they are.

- eb7308b: `--minify` 가 함수 안의 변수에 가장 짧은 이름을 줍니다. 함수가 읽지 않는 바깥 변수의 이름을 다시 쓰고, 한 글자
  이름도 다른 이름처럼 바꿉니다. 패키지 228개에서 gzip 크기가 평균 3% 줄었습니다(rxjs 9.8%). 한 글자 이름의 함수와 클래스도
  이제 `.name` 이 바뀌므로, 이름이 필요하면 `--keep-names` 를 쓰세요. `--minify` 출력에서
  `catch (error) { var error = 2 }` 의 `error` 가 옛 값을 읽던 문제와, ES5 출력에서 나란한 두 블록의 변수가 같은
  이름을 받아 앞의 변수를 붙잡은 함수가 뒤의 값을 읽던 문제도 고쳤습니다.
- c3b6b0f: 개발 중에 새 파일을 만들어 import하거나 import를 지워도 앱의 상태가 남습니다.

  예전에는 모듈이 하나라도 늘거나 줄면 웹 페이지와 React Native 앱이 전체를 새로 읽었습니다. 이제 새 모듈을 갱신에 함께 보냅니다. React Native 앱은 이때 전체 번들을 다시 만들 때까지 기다리지도 않습니다. `zntc dev`의 웹 페이지는 새로 만든 JSON이나 이미지를 import할 때도 새로 읽지 않습니다. stylesheet나 설정 파일이 바뀌면 전과 같이 새로 읽습니다.

  `watch()`의 `onRebuild`와 `--watch-json`은 모듈이 늘거나 줄면 `graphChanged: true`와 함께 `updates`를 알립니다. `updates`가 있으면 그것만 적용해도 되고, 없으면 전체를 새로 읽어야 합니다. `graphChanged`만 보고 새로 읽던 코드는 그대로 동작합니다.

- 857f7a8: - `new URL("./logo.svg", import.meta.url)` emits the file and points to it. The URL was left as it was and led nowhere. It follows `--asset-names` and `--public-path`, and works in split chunks, classic scripts and workers. A file that does not exist is a warning.
  - `import()` with attributes, such as `import("./data.json", { with: { type: "json" } })`, works in a bundle. It kept the path of the source file and failed when it ran.
  - `import defer` is a warning. The module runs right away, which nothing told before.
- 67f9b68: A package with `exports` can import itself by its own name, as in Node. Such an import failed, or took another installed version of the package.
- efcdcdd: Plugins can use `namespace` in `onResolve`, `onLoad` and `onTransform` as in esbuild. It was ignored before, so an `onLoad` for virtual modules received every file. A module is identified by its namespace and path, and `onLoad` may return `resolveDir` to say where its imports are looked up. An `onLoad` without a namespace also receives the modules of other namespaces; add `namespace: "file"` if it reads from the disk.
- e9080e8: Keep the folders of the source with `--preserve-modules`. Without `--preserve-modules-root`, and for files outside of it, only the file name was used, so `button/index.js` and `input/index.js` stopped the build with `OutputPathCollision`. Names start at the root now, or at the folder that all files of the output share.

  | Source         | before          | now             | now with `--preserve-modules-root=src` |
  | -------------- | --------------- | --------------- | -------------------------------------- |
  | `src/index.js` | `dist/index.js` | `dist/index.js` | `dist/index.js`                        |
  | `src/lib/x.js` | `dist/x.js`     | `dist/lib/x.js` | `dist/lib/x.js`                        |

  If a dependency is part of the output, the shared folder is the one above `src` and `node_modules`, and the entry becomes `dist/src/index.js`. Pass `--preserve-modules-root=src` (`preserveModulesRoot`) to keep it at `dist/index.js`. If you pointed to flat names such as `dist/x.js`, for example in `exports` of `package.json`, change them to `dist/lib/x.js`. Builds with all files in one folder, or all files below the given root, stay the same.

  A relative `preserveModulesRoot` in the API and in config files now counts from the working directory. It had no effect.

- 8040d76: React Native 번들이 Metro 와 똑같은 asset 파일을 만듭니다.
  - `--dev` 빌드에서도 `--assets-dest` 로 asset 을 복사합니다. 실제 기기에 올리는 Debug 빌드에서 이미지가 빠지지 않습니다.
  - `--asset-catalog-dest` 를 지원합니다. iOS 이미지를 `RNAssets.xcassets` 에 넣습니다.
  - 1x/2x/3x 파일이 없는 이미지(예: `logo@4x.png` 하나뿐)도 iOS 에 복사합니다.
  - 번들 옆에 `logo-a449faeb.png` 같은 사본을 더는 남기지 않습니다. React Native 가 읽지 않는 파일이라 APK 만 커졌습니다.
  - asset 을 쓰는데 `--assets-dest` 가 없으면 알려 줍니다. React Native 안의 순환 import 경고는 보이지 않습니다.

- a803370: `zntc bundle --platform=react-native --hermes-bytecode` 로 Hermes 바이트코드를 만듭니다. 프로젝트의 React Native 가 쓰는 `hermesc` 를 찾아 쓰고, 소스맵을 원본까지 이어지게 합치며, debug ID 를 유지합니다. JS 에서는 `@zntc/react-native` 의 `compileHermesBytecode` 와 `findHermesCompiler` 를 쓸 수 있습니다.
- 970cb19: `zntc dev --platform=react-native` 의 기본값을 React Native 앱에 맞췄습니다.
  - 포트를 정하지 않으면 8081 을 씁니다. 전에는 웹 서버의 12300 을 써서 앱이 접속하지 못했습니다. `run-ios` 와 `run-android` 가 넘기는 `RCT_METRO_PORT` 도 따릅니다.
  - `localhost` 가 IPv4 로 열립니다. macOS 에서 IPv6 로만 열려 Android 에뮬레이터가 접속하지 못하던 문제입니다.
  - 진입 파일을 생략하면 플랫폼마다 `index.<플랫폼>.js`, `index.js` 를 찾습니다.
  - `--rn-platform` 을 생략하면 iOS 를 미리 빌드하지 않고, 앱이 요청한 플랫폼만 빌드합니다. JS API 에서는 `prebuild: false` 입니다.
  - 같은 프로젝트의 서버가 이미 떠 있으면 알리고 끝납니다. 다른 프로그램이 쓰는 포트면 오류로 끝납니다.

- dac0ba6: `zntc dev --platform=react-native` 도 `--certfile` 과 `--keyfile` 을 받아 https 로 열립니다. 전에는 두 옵션을 말없이 무시했습니다. JS API 에서는 `serveRn` 의 `https: { cert, key }` 입니다.
- 3e4942b: Stop with an explanation when `splitting` is used with `platform: "react-native"`. React Native loads one file, so the other files of such a build were never loaded. `import()` works without `splitting`: the module is in the bundle and runs when `import()` is called. `format: "iife"` can still be split, for apps that load further files with code of their own.
- f096e59: `--minify` 와 코드 분할을 함께 쓰면 청크끼리 주고받는 이름이 두세 글자로 짧아집니다. 이름은 파일과 export 로만
  정해지므로 앱의 다른 파일이 바뀌어도 그대로이고, 그 청크의 파일 이름(해시)도 바뀌지 않습니다. 진입 파일과
  `import()` 로 여는 파일의 export 이름은 그대로입니다. 결과 파일의 `exports`
  목록에는 파일에 실제로 적힌 이름이 나옵니다.
- 0a98a34: 앱 폴더 밖의 스타일도 앱 안의 스타일과 똑같이 처리합니다. 공용 폴더나 워크스페이스 패키지의 `.scss`, `.module.css`, 일반 CSS를 JS·CSS·HTML에서 바로 쓸 수 있고, 앱의 Sass·PostCSS 설정이 적용됩니다. `node_modules`에 설치된 패키지의 `.scss`와 `.module.css`도 import할 수 있습니다.

  같이 바뀐 것:
  - `@import`된 CSS를 고치면 새로고침 없이 스타일만 바뀝니다.
  - PostCSS·Sass·CSS Modules를 쓰는 앱의 오류가 임시 폴더 대신 사용자 파일의 경로를 알려 줍니다.
  - 감시 이벤트의 오류 항목에 오류 종류(`code`)가 들어갑니다.
  - `@zntc/web`의 `rewriteSassReferences`, `rewriteCssModuleReferences`, `isStyleReferenceSource`, `runPostcssIfConfigured`를 없앴습니다. 이제 번들러가 경로를 해석할 때 처리된 스타일을 고릅니다.

- 02cd7f5: PostCSS·Sass·CSS Modules를 쓰는 앱을 더 이상 임시 폴더에 통째로 복사하지 않습니다. 원본은 있는 자리에서 읽고 만든 CSS만 임시 폴더에 씁니다. 파일이 많은 앱일수록 `zntc build`와 `zntc dev`의 시작이 빨라집니다. 파일이 25,000개인 앱에서 빌드가 약 11초에서 1.6초로 줄었습니다.

  같이 바뀐 것:
  - metafile과 플러그인에 임시 폴더 대신 실제 파일의 경로가 나옵니다. 스타일의 `onLoad`에는 처리된 내용이 있는 파일의 경로가 갑니다.
  - 앱 밖의 `.scss`, `.module.css`를 쓰면 소스맵에 임시 폴더의 경로가 들어가 빌드할 때마다 결과가 달라지던 문제를 고쳤습니다.
  - 소스가 그대로인데도 빌드할 때마다 청크 파일의 이름이 바뀔 수 있던 문제를 고쳤습니다. `--jsx-dev`의 파일 이름과 styled-components의 `componentId`에도 임시 폴더가 섞여 있었습니다.
  - `--disk-cache`가 이런 앱에서는 한 번도 맞지 않고 빌드할 때마다 파일만 늘어나던 문제를 고쳤습니다.
  - `runBeforeMain`의 파일을 앱에서도 불러오면 두 번 실행되던 문제를 고쳤습니다.
  - `look.css`와 `look.scss`가 함께 있으면 `look.css`를 불러도 `look.scss`의 결과가 나오던 문제를 고쳤습니다.
  - 개발 서버에서 스타일시트를 삭제해도 `public`에서 가져온 같은 이름의 소스맵은 유지됩니다.
  - `import.meta.glob('./*.js')`에 CSS Modules와 Sass용으로 만든 파일이 섞이던 문제를 고쳤습니다.
  - PostCSS 플러그인이 `@import "./look.css"`를 직접 읽는 경우 `look.scss`만 있으면 이제 찾지 못합니다. 오류 문구가 `look.scss`를 알려 줍니다. 스크립트나 다른 Sass 파일에서 불러 주세요.
  - `@zntc/web`의 `prepareAppCssPipelineRoot`는 `prepareAppStyles`로 바뀌었고, `runPostcssForAppDev`, `transformCssPreprocessors`, `transformCssModules`, `cssPreprocessorProxyPath`, `blameOriginals`, `cleanupPostcssTempRoot`를 없앴습니다.

- c038330: Settings from every config that a `tsconfig.json` extends are applied, including lists, packages and configs that extend others themselves. Relative paths count from the config that contains them. A config that is missing, broken or extends itself is reported with its position. Projects that inherit settings such as `jsx`, `paths` or `target` may build differently, because those were partly ignored.

### Patch Changes

- 4b3d7af: Check the read-only attribute on the open Windows output file before writing to it.
- 27132cc: Keep full 64-bit module owner IDs and warning hashes on 32-bit Windows. Resolve Windows SDK libraries without invoking pkg-config.
- Avoid repeated scans when linking exports and writing compressed output. Write JavaScript directly when no output transformation is needed.
- 077f15e: Reduce memory use when bundling CommonJS dependencies. A wrapper now copies the reference table only when it binds a previously unresolved reference. Earlier snapshots keep their original information.
- 03e9713: Reduce peak memory when bundling with source maps. Reuse source text while the bundle is being written, release module output as it is joined and avoid copying the finished map. Fix cleanup if source map allocation fails.
- 21ed0a2: Keep route styles out of other tabs when the dev server compiles a first visit and a CSS edit together. The open page receives the edited stylesheet without losing its state.
- c40961b: In `zntc dev --lazy`, opening a route in one tab no longer adds its styles to the initial page in other tabs. Editing those styles updates only tabs that loaded the route.
- 2304244: Reduce work in minified ES module bundles when many files use a few members each from a large namespace. Resolve only those members when all reads are known.
- 304e890: Reuse up to 256 KiB of temporary space per worker when emitting bundles. Avoid copying source files into temporary source maps that only contribute mappings and names.
- e798c7d: Bundling reuses temporary parser memory across files in each worker batch. The scanner also skips redundant file metadata reads, AST visits for inactive plugins, and disk cache writes for modules whose license comments or Unicode line breaks require a fresh parse.
- e99236a: Speed up bundles with many lazy modules by validating runtime factory names once per emission range and hot update writer.
- cf2bde4: The development server reuses the module graph for edits to already requested lazy routes when the requested paths and dependencies stay the same. It rediscovers the graph when another route loads or an import changes. Repeated builds also reuse identical namespace reads.
- cf2bde4: Standalone transpilation reuses the set of nodes in the finished program while checking symbol identities and releases temporary tables before generating code. Bundling reserves room for strict mode directives when moving syntax trees out of parser memory.
- 6689605: The first request for a lazy route now waits for the file watcher to finish writing the chunk and its CSS. Concurrent visits share that build. A stale chunk on disk cannot satisfy the request before the new build finishes.
- 945aa0e: In a live development build, an unchanged ES module keeps its prepared strict functions across edits. The watcher no longer copies its scopes and references into the same module's memory with each save.

- Prevent macOS dev servers from stalling after a config or environment edit when the system is busy closing a recursive file watcher.
- Keep shared CommonJS imports defined in split bundles when a side-effect-free file only re-exports an import. This fixes a missing `useId` binding in `@headlessui/react` menus.

- Remove getters for declarations discarded by tree shaking in dynamically imported modules. Keep generated names short when several files refer to the same package initializer.

- c1a2f9c: Give `import.meta.url` a value in CommonJS, UMD, AMD and IIFE output for the browser and for `platform: "neutral"`. It was an empty string, so `new URL(name, import.meta.url)` and `createRequire(import.meta.url)` threw an error. It is now the address of the script, as it already was for workers, and the address of the file when Node loads a CommonJS or UMD output. This also holds for one file (`zntc file.js --format=cjs`, `transpile()`).
- d92169d: Leave a name out of the output that two `export *` give to different values, as the language does. With `--preserve-modules` such a file did not run at all. Files that `export *` from each other no longer end in `Maximum call stack size exceeded` in preserved CommonJS output.
- d723b15: Async generators that use `arguments` can be built for ES2015 to ES2017 when they are methods or have a parameter with a default. They ended with a build error.
- 25f2bac: A function for ES5 that has a default inside of a parameter pattern, a rest parameter and `arguments` in its body no longer fails with "arguments$1 is not defined".
- fa2207b: Keep the arguments of an unused call that is marked with `/* @__PURE__ */` valid. `make(...list)` left `...list` as a statement, which is a syntax error. With `minifySyntax` alone the comment stayed in front of an argument (`/* @__PURE__ */ effect()`), so the next bundler dropped that call. The mark is written once now, not twice, and only in front of its own call.
- 96ae6f6: React Native 번들의 이미지 정보에서 `fileSystemLocation` 을 뺍니다. 개발자 PC 의 절대 경로가 이미지마다 앱에 들어갔습니다. React Native 는 이 값을 읽지 않고, Metro 도 번들에 넣지 않습니다.
- 09b50ef: Keep the value before `?.` when a default of an assigned pattern pauses a generator or async function, as in `[a = list?.[await key()]] = []`. For ES5 and React Native the value was lost and the code threw a TypeError.
- da13af1: Lower an array pattern that is assigned inside a block of a generator or async function for ES5, as in `while (b) { let a; [a, b] = [1, 2]; yield a; }`. The process ended with "iterator expression cannot move its source reference", so apps with a current `@apollo/client` could not be built.
- 876dd67: `--target=es2017` 에서 `async function*` 이 다운레벨되지 않던 문제를 고쳤습니다 (#4628).

  async generator 는 **ES2018** 문법인데, 낮추기 호출이 "async 를 지원하지 않는 타겟인가" 검사 **안에 중첩**돼 있었습니다. es2017 은 async 도 generator 도 네이티브라 그 검사에 걸리지 않아, 타겟이 **파싱조차 못 하는** `async function*` 이 그대로 출력됐습니다. es5·es2015·es2016 이 멀쩡했던 건 `async_await` 비트가 켜져 우연히 걸렸기 때문입니다. 이제 자기 비트(`async_generator`, ES2018)로 게이트합니다.

  같이 고친 것: 낮춰진 async generator 안의 **`yield*` 위임**이 런타임에 깨지고 있었습니다(es5·es2015·es2016 에 이미 있던 결함). `__asyncGenerator` 의 inner 는 동기 generator 라, async iterable 에 `Symbol.iterator` 를 찾다 `is not iterable` 로 죽었습니다. tslib 호환 `__asyncDelegator` 를 추가해 `yield* X` 를 `yield __await(yield* __asyncDelegator(__asyncValues(X)))` 로 변환합니다.

  esnext 부터 es5 까지 6개 타겟이 **동일한 런타임 결과**를 내는 것을 확인했습니다 — sync iterable 위임, 위임 반환값, 중첩 위임, `throw` 전파와 `catch`/`finally`, 조기 `return()` 전파 포함.

- 0da0607: Emit the async-generator runtime helper family with its selected SymbolId names.
- d8ad842: `async *m() {}` **메서드**가 다운레벨되지 않던 문제를 고쳤습니다 (#4628 후속).

  #4628 은 최상위 `async function*` 만 덮었습니다. 클래스/객체 메서드는 각각 다른 경로를 타서, `class C { async *m() {} }` 가 **es2015·es2016·es2017 에서 그대로 남아** 타겟 엔진이 파싱조차 못 했습니다. es2015/es2016 은 이전부터 있던 결함이고, es2017 은 #4628 의 범위인데 수정이 닿지 않았습니다.

  같이 고친 것:
  - **es5 에서 async generator 메서드가 Promise 를 돌려줬습니다.** class→함수 낮추기 경로가 이를 일반 async 처럼 `__async(...)` 로 감싸, `for await` 이 `o[Symbol.iterator] is not a function` 으로 죽었습니다. 기존 결함입니다.
  - **`super` 가 든 async generator 메서드.** 본문이 home object 없는 `function*` 으로 옮겨지므로 raw `super` 는 SyntaxError 입니다 — 추출 컨텍스트를 켜 `__superGet(...)` 으로 낮춥니다.

  esnext·es2022·es2018 에서는 네이티브 `async *m()` 을 그대로 둡니다.

- d66a9aa: 다운레벨된 async generator 의 세 가지 의미론 결함을 고쳤습니다 (#4705).
  1. **`finally` 안에 `await` 가 있으면 `.return()`/`for await … break` 때 finally 의 나머지가 실행되지 않던 문제** — #4700 이 넣은 "return 인 채로 재개" 규칙이 `yield*` 위임용 await 뿐 아니라 평범한 `await` 에도 적용된 탓입니다. 리소스 해제·락 반납 같은 cleanup 이 조용히 건너뛰어졌습니다. 위임이 없어도 재현됩니다.
  2. **IteratorResult 키 순서** — `{done, value}` → `{value, done}` (스펙 CreateIterResultObject).
  3. **`yield <promise>` 가 await 되지 않던 문제(기존 결함)** — `yield Promise.resolve(1)` 이 Promise 를 그대로 내보내고, 거부되면 generator 안 `catch` 로 잡히지 않고 프로세스가 죽었습니다.

  세 건 모두 `__asyncGenerator` 의 `step()` 한 곳에서 비롯됩니다. es2018 이상 타겟의 산출물은 그대로입니다.

- d9325d3: An `iife` in one file waits for a module with top-level `await` that is imported and also opened with `import()`. What the import read was `undefined`.
- 25a4e73: Accept `await` in an async arrow function inside of a static block: `static { (async () => { await ready; })(); }`. It was refused for every target. The block itself still may not use it.
- ded0096: Treat a bundled file as an ES module when top-level `await` is its only module syntax. In CJS, IIFE, UMD and AMD output the `await` was left outside of any function, which is a syntax error.
- acf69f4: The files behind an index file that only passes on exports always run in the order of its statements. With many threads the order could change from build to build.
- 3c6757c: Show the new component when a barrel points to another file. After a save of `index.ts` from `export { A as Button } from './a'` to `export { B as Button } from './b'`, the files that import `Button` from it kept the old one, on the page and in the bundle of `watch()`. They are part of the update now.
- 1d7925e: `sideEffects: false` 인 패키지의 배럴 파일에 스스로 실행하는 코드가 있으면 `ReferenceError: ... is not defined` 로 죽던 문제를 고쳤습니다.

  ```js
  import { init } from './observe';
  if (typeof window !== 'undefined') init();
  export { Image } from './Image';
  ```

  `Image` 만 가져가면 `init` 은 번들에서 빠지는데 `init()` 을 부르는 문장은 남았습니다. Expo SDK 57 의 `expo-image` 가 이 모양입니다. 이제 둘 다 남습니다.

- a6e48f1: 개발 중에 `export *`로 다시 내보내는 파일이 뒤쪽 파일의 새 export를 알지 못하던 문제를 고쳤습니다.

  `export * from './leaf'`만 있는 파일은 글자가 바뀌지 않아서 다시 만들지 않았습니다. 그래서 `leaf`에 export를 더하면 `import * as all from './barrel'`이나 `require('./barrel')`에서 `undefined`였고, 개발 서버를 다시 켜야 보였습니다. 이제 다시 내보내는 이름이 바뀌면 그 파일도 새로 만들어 갱신에 함께 보냅니다. 뒤쪽 파일이 CommonJS여도 마찬가지입니다.

- 9859f65: `--target=es5` 번들에서 함수 안 블록의 변수와 이름이 바뀐 최상위 변수가 같은 이름을 받아, 함수가 바깥 변수
  대신 안쪽 변수를 읽던 문제를 고쳤습니다. 두 파일이 같은 이름의 최상위 변수를 가질 때 일어났습니다.
- 4808530: 여러 모듈이 최상위 블록 안의 변수를 함께 쓰던 문제를 고쳤습니다. ES5와 React Native에서는 `if (…) { const x = … }`의 `x`가 `var`로 바뀌어 번들 전체의 변수가 되는데, 이름이 같은 다른 모듈의 변수와 하나로 합쳐져 나중에 실행된 모듈의 값이 조용히 읽혔습니다. 0.1.10에는 React Native 번들과 압축한 번들에서 이 문제가 없었습니다. 압축한 번들에서는 이름이 서로 다른 변수도 합쳐질 수 있었습니다.
- 5865c17: Keep what the body of a loop writes to its variable when a function in the body uses the variable, as in `for (let i = 0; i < 3;) { list.push(() => i); i++; }`. For ES5 and React Native the change was lost, and this loop never ended.
- 1239b72: Retain safe static-field member calls on bound call-result receivers without reanalyzing their exact semantic graph.
- 56e372e: Retain safe optional receiver-chain member calls on bound call-result receivers in static field initializers.
- 36a11e5: Retain the exact semantic graph for optional member invocations on bound call-result receivers when their receiver calls and computed keys pass the static-field safety gate.
- 59684e0: Retain safe optional member reads on bound call-result receivers in static field initializers.
- 3f4f26c: Retain safe static-field reads through bound call-result member chains without semantic reanalysis.
- bf04bae: Retain bound computed member optional invocations in safe static-field initializers while keeping unsafe key and receiver forms on reanalysis (#4819).
- 2b0ff45: Retain safe bound deep optional member receiver calls in static-field initializers.
- e265deb: Retain bound direct member optional invocations in safe static-field initializers while keeping other receiver forms on reanalysis (#4819).
- e5aab8b: Retain safe bound optional receiver chains with optional member invocations in static-field initializers (#4819).
- 6bf51d4: Retain bound direct optional calls in static-field initializers while preserving computed-key reanalysis (#4819).
- 99c5e39: A `package.json` that is not valid JSON or cannot be read is named with its path, line and column. Such a file counted as missing without a word: the import of the package failed with "Cannot resolve module" only, or the build went on without the settings of the file. It is an error when an import of that package cannot be resolved, otherwise a warning.
- 60bde7e: Builds use all cores again, up to 16, instead of 4. A React Native app builds in about two thirds of the time.
- ad720a0: Reduce disk cache reads and writes by grouping small module snapshots. Large modules still use individual cache files.
- 09ffcb0: Keep callback-local temporary bindings isolated from nested bindings that reuse the same name span.
  - The callback handoff now relies on the producer's exact binding identity instead of scanning live AST bindings by span.
  - Nested function bindings and their references retain their own SymbolId and ScopeId.

- 4e50c9e: Bind generator callback temps through their exact allocation identity and owner scope (#4819).
- 7e1bbbd: `import * as ns` 로 읽은 함수를 `ns.f()` 로 부르면 그 함수가 `this` 로 받은 이름공간에서 파일의 모든 이름을 읽을 수 있습니다. 전에는 `this` 가 비거나, `this` 로만 읽는 이름이 번들에서 빠졌습니다. `this` 를 읽지 않는 함수의 호출은 전과 같이 필요한 이름만 남깁니다.
- 21056c9: `let` 이 없는 타깃(ES5, Safari 10, React Native 등)으로 빌드할 때, 클로저가 변수를 붙잡는 반복문 안에서 쓴 `arguments` 와 `new.target` 이 바깥 함수의 값이 아니라 반복문을 위해 만든 함수의 값이 되던 문제를 고칩니다. 클래스를 그대로 두는 타깃에서 그런 반복문 안의 `super` 가 문법 오류를 내던 문제도 고칩니다.
- 9f2358d: `zntc dev` no longer misses changes to files outside the app folder, like a stylesheet of the monorepo that the app imports. It relied on events of the system alone, which macOS drops when it is busy and does not send at all right after the server has started. The server now compares these files every second as well. A file that was saved while the server was reading it is read again.
- 18b0f7e: A changed `export let` is seen in other chunks of a split `cjs`, `iife`, `umd` or `amd` build. They kept the value that it had when they were loaded.
- e595b0e: The check that every transformed file goes through takes about half the time and finds the same faults.
- 08fcff2: Tree shaking and linking spend less time on looking up exports and imports.
- 111ccb6: Prune unused CommonJS exports when a folded block runs a check before forwarding a module. Preserve execution order and keep all exports when another statement can observe them.
- 4112b3e: `let`·`const`·`class` 를 `var` 로 낮출 때, 초기화보다 먼저 실행될 수 있는 읽기만 검사합니다. 선언 뒤에 만든 콜백이나 선언 뒤에만 부르는 함수 안에서 읽는 변수에도 검사가 붙었습니다. 대부분의 React 컴포넌트가 여기에 해당합니다.
- 80e8ac9: Keep files that import each other in one chunk when one of them is also opened with `import()`. With `--splitting` their chunks needed each other: the files ran in another order, and with `--format=cjs`, `iife` or `umd` values were `undefined` depending on which chunk was loaded first. Such a file has no chunk of its own any more.
- 4c286c6: Build circular files with `--preserve-modules --format=cjs` when one of them has an `export * as` that nobody uses. The build ended with `InvalidSynchronousModuleDependency`.
- ab47d65: Keep CommonJS `exports.X` assignments that are only read through `exports` or `module.exports` inside functions after CJS wrapper parameters gained symbol identities (fixes bundling `mime-types`).
- a518663: CommonJS runtime factory 선언과 wrapper 호출이 같은 graph-level semantic `SymbolId`를 사용합니다. 최종 이름은 linker rename table에서 공유합니다 (#4819).
- 9e4eae0: Code-split CJS runtime factory aliases now use the exact runtime SymbolID rename pass across the module graph (#4819).
- 8cecd3e: Track raw CommonJS runtime helper locals by synthetic symbol identity.
- 50faa97: 단일 번들의 CJS runtime factory 이름을 exact `SymbolId` 기반 linker rename pass에서 결정합니다 (#4819).
- 4d14d32: semantic-less CJS wrapper가 있는 그래프도 runtime factory를 일반 SymbolID rename 경로에 연결합니다.
- 318e91d: CommonJS 래퍼의 `exports`/`module` 매개변수와 자유 참조에 semantic `SymbolId`를 연결합니다. 최상위 `var exports`/`var module` 재선언은 같은 ID를 공유해 축약 빌드에서도 Node의 CommonJS 동작을 유지합니다 (#4819).
- 8b244fb: 클래스 computed 키와 필드 다운레벨의 결함을 한꺼번에 고쳤습니다 (#4723).

  **크래시·파싱 불가**
  - `--target=es2015`~`es2021` 에서 **static 필드가 있는 익명 클래스 식**(`f(class { static [k] = 1 })`)이 **컴파일러를 죽였습니다.**
  - `--target=es5` 에서 generator 안 클래스의 computed 키에 `yield` 가 있으면 산출물이 파싱되지 않았습니다(키가 클래스 IIFE 라는 **새 함수** 안으로 들어감).
  - es2015~es2021 에서도 필드가 있는 클래스의 메서드·접근자 키에 `yield` 가 있으면 같은 이유로 파싱되지 않았습니다.

  **값이 틀림**
  - 인스턴스 필드의 computed 키가 **인스턴스를 만들 때마다 재평가**됐습니다(`class { [f()] = 1 }` 에서 `f` 가 여러 번 호출). 키는 클래스 정의 시점에 한 번만 평가돼야 합니다.
  - es5 에서 **generator 안의 클래스 선언이 모듈 최상위로 끌려 나가** 바깥 변수를 잃었습니다(yield 가 없어도 재현).
  - async generator 안 클래스 키의 `await` 가 제대로 표시되지 않아 키가 `undefined` 가 됐습니다.
  - `const X = class {…}` 를 낮추면 `X.name` 이 `"_Class"`/`"_a"`/`""` 가 되던 것을 선언 이름 `"X"` 로 지킵니다.

  필드가 있고 computed 키가 있는 클래스는 이제 **모든 멤버의 키를 소스 순서대로 클래스 앞에서 한 번** 평가합니다.

- 6a6c145: Build class expressions whose base is an expression with a global name, like `f(class extends (Map) {})` or `class extends (0, Error) {}`, for ES5 and React Native again. The build was refused when nothing in front of the class in the file had to be lowered.
- 2dfd430: Require the bundler graph pre-pass when class syntax or public class fields are lowered, even when related target feature bits are configured independently (#4819).
- 850ba9d: Build classes with a base class or a computed key like `[Symbol.iterator]` for ES5 and React Native when they stand in a loop with `await` or `yield` whose variable is used by a function. The build was refused.
- 3b813fc: Keep an unused class in a function, a block or a `try` for ES5 when creating it can throw or run code, for example `class C extends Base {}` where `Base` is no class. It was left out with `--minify-syntax`, and the error with it.
- 3f3735f: A class that reads its own name in a computed key, as in `class C { [C.x]() {} }`, compiles for older targets and throws the `ReferenceError` of the source. With `--target=es5` the compiler crashed or gave the method a wrong name, and a field like `static [C.x] = 1` failed for every target below `es2022`.
- 53615bf: Preserve global name lookups in computed class keys inside lowered async generators and instance field initializers.
- 230055d: 클래스 메서드의 `async` / `generator` 가 타겟에 맞춰 다운레벨되지 않던 문제를 고쳤습니다 (#4699).
  - **`async m()` @ `--target=es2015` · `es2016`** — `async` 는 ES2017 인데 그대로 남아 타겟 엔진이 파싱조차 못 했습니다.
  - **`*m()` @ `--target=es5`** — class→함수 낮추기 경로가 `is_async` 만 분기해서, generator 단독은 플래그가 보존된 채 `function*` 으로 남았습니다.

  같은 모양이라도 최상위 함수와 객체 리터럴 메서드는 정상이었습니다 — **클래스 메서드만** 별도 dispatch 라 어느 낮추기 경로도 타지 않았습니다. `async *m()`(#4628)이 쓰던 훅을 세 축(`async` / `generator` / `async generator`)으로 일반화했습니다.

  `super` 를 쓰는 메서드도 함께 처리합니다 — 본문이 다른 함수로 옮겨지므로 `__superGet(...)` 으로 낮춥니다. 네이티브로 지원하는 타겟(es2017 의 `async`, es2015 의 generator)에서는 그대로 둡니다.

  같이 고친 것 — **`arguments` 캡처**. 본문이 `__async(function*(){…})` / `__generator(this, function(_state){…})` 안쪽으로 옮겨지면 `arguments` 가 **그 안쪽 함수의 것**을 가리킵니다. `this` 는 `.call(this)` 로 따로 전달되는데 `arguments` 만 빠져 있었고(arrow 다운레벨에만 걸린 게이트), 최상위 함수·객체 메서드에도 이미 있던 결함입니다.

  ```js
  // 수정 전, --target=es2015
  async function f() { return arguments; }
  → function f() { return __async(function*() { return arguments; }).call(this); }  // 빈 arguments
  // --target=es5 의 generator 는 `[_state]` 를 가리켜 `[object Object]` 가 나왔습니다.
  ```

  이제 바깥 wrapper 가 `var _arguments = arguments` 를 선언하고 본문이 그걸 참조합니다. `async *` 는 `__asyncGenerator(this, arguments, fn)` 이 이미 인자로 넘기므로 그대로 둡니다.

- 3c75a5a: Keep the name of a class for its static fields when one file is minified with `keepNames` (`transpile()`, `zntc file.js`). `static id = this.name` saw the short name, because the real one came back only behind the class. Bundles were right.
- aefc491: Lower a class expression with fields, such as `class { z = value; }`, in a block of an async or generator function. The build stopped with "Generic prepass output failed exact semantic identity validation".
- f309c8e: Build classes for es2015 to es2021 with a static field and another field whose value holds a class, as in `class Panel { static count = 0; #view = class { static name = "view"; }; }`. The build was refused.
- adbb893: Build files for ES5 and React Native in which a function reads a class of a loop body that waits with `await` or `yield`. The build stopped with an error.
- 06d7e7a: Build a class with private members that has another, unnamed class with private members inside a `static { … }` block, as in `class C { static { new (class { #q = 0 })(); } #p = 0; }`, for ES2015 to ES2021. The build ended with "Generic prepass output failed exact semantic identity validation".
- dc62e37: Build unnamed classes that are the values of computed static fields inside each other, as in `class A { static [k] = class { static [k] = class {} } }`, for ES2015 to ES2021. The build ended with "runtime computed-key name reference has no producer SymbolId".
- c8e274c: CLI가 서버를 열거나 React Native 개발 서버의 포트를 확인할 때만 HTTP 또는 HTTPS 모듈을 불러오도록 해 일반 빌드의 시작 비용을 줄였습니다.
- 94ac572: Large projects are read faster: the closest package.json is looked up once for each folder.
- f971003: Remove unused ESM initializers that only construct closures, including calls to imported factory functions. Keep effects in arguments and parameter defaults.
- c85feb8: Lower a function in the head of a loop that reads the variable of the loop, as in `for (const x of (read = () => x, list))`, when another variable in the file has the same name. The compiler stopped with "invalid transform semantic edit: InvalidScope".
- 1a23c32: Keep the value of an arrow function that starts with a comment of several lines when it becomes a normal function (`--target=es5`). `return` was followed by a line break, so the function returned undefined.
- 369e2c0: Keep CommonJS modules that a file behind `import()` re-exports, and all of their names when the default is used. `import('./barrel.js')` gave `undefined` for `export { default as X } from './x.cjs'`.
- 392b001: Read the default of a CommonJS module through the namespace of an ES module: `import * as ns from './barrel.js'` with `export { default as X } from './x.cjs'` in the barrel. The bundle stopped with "\_\_toESM is not defined", and `new ns.X()` called `X` instead.
- ed1e639: Give CommonJS files their `__filename` and `__dirname` in ES modules for Node. A bundle with `platform: "node"` and `format: "esm"` that contained, for example, `typescript` stopped with "\_\_filename is not defined in ES module scope". The names are now `import.meta.filename` and `import.meta.dirname`, the path of the output file, as in the `cjs` format.
- 1c1aa88: Import a CommonJS file that has a chunk of its own, because it is an entry or is opened with `import()`, from another chunk in split `cjs`, `iife`, `umd` and `amd` output. The importing chunk stopped with "require_x is not defined".
- 586bb66: Apps with large CommonJS files are built a little faster.
- dc1b958: Fix "require_x is not defined" with `splitting` when an ES module that is loaded with `require()` exports names of a CommonJS file in another chunk: `export * as old from './old.cjs'`.
- eaabc8c: A name that a file re-exports from a CommonJS module, as in `export { a } from "./a.cjs"` or `export * from "./a.cjs"`, keeps its value in the files that import it. When another file of the bundle had a variable of the same name, the output could not be parsed ("Identifier 'a' has already been declared"), or both files read the same value. In a file that `require()` or `import()` loads, functions that read such a name stopped with "a is not defined".
- 7c03535: Export the namespace of a CommonJS file with its names. `import { ns } from "./names.js"` with `export * as ns from "./code.cjs"` (or `import * as ns` and `export { ns }`) gave an empty object, or one without `default`, and with `--splitting` and `--preserve-modules` the output read a name that nothing declares.
- b0891e2: Read the namespace of a CommonJS file inside of another namespace in preserved files: `import { z } from "./names.js"; z.code.f()`, where `names.js` has `export * as z` and that file `export * as code from "./code.cjs"`, ended with "\_\_toESM is not defined".
- 4c9a26c: Apps with many CommonJS files are built a little faster.
- a5a07f2: Give a namespace the names of CommonJS files that a file passes on with `export *`. `export * as ns` of such a file had none of them (also for React Native), `import()` with `--splitting` lost them in ES module and IIFE output, a library built as IIFE or UMD did not return them, and `import * as ns` had a `default` that `export *` does not pass on. With `--preserve-modules --format=cjs` such a file with a default of its own stopped the build ("InvalidPmDefaultBuiltin").
- 55852d4: `"sideEffects": false` 패키지의 CommonJS 파일에서 필요한 문장이 빠지던 문제를 고쳤습니다. 쓰이는 파일은 맨 위의 호출과 대입을 그대로 실행하고, 파일이 스스로 읽는 export(`exports.c = exports.b + 1`)도 남습니다. `validator` 를 `import()` 하면 `Cannot set properties of undefined` 로 멈췄습니다.
- c0ffc33: Keep computed field names separate for classes created in a loop. Preserve the scope of loop variables when minifying arrow calls in computed keys.
- 4e744cc: Build ES5 output for class expressions with computed keys in static blocks, static fields and parameter defaults. The compiler crashed.
- e81777c: `zntc dev src/index.js --platform=react-native` reads the `zntc.config` and the `.env` files of the app. With an entry in a subfolder it looked only in that subfolder and ignored the config without a word. An app can also be started from a folder above it.
- 187d4ae: Build `const X = class extends HTMLElement { … }`, and every other class without a name that is kept in a `const` and extends a global, for ES5 and React Native. The build stopped with an error.
- 66b0f1f: Bundle files whose path is put together from constants: `require('./a' + '.js')`, `import('./a' + '.js')` and templates without a value, as esbuild, Rolldown, webpack and Rspack do. The call stayed as it was and failed where the bundle ran. With `minify` it could become an import later on, and a missing file inside of `try` then stopped the build.
- 0827b45: Show a changed number or boolean after a save. `import { SIZE } from './config'` was replaced by the value in development on the web, so after an edit of `config.js` the page ran again with the old value until it was loaded anew.
- 9cdfb2a: Do not list `constructor` in a `for…in` loop over an instance of a class with `extends` in ES5 and React Native output. A class with `extends null` works there, too.
- f0b5ee7: Write valid code for React Native when a class expression has a constructor with default, rest or destructured parameters, as in `const Store = class { constructor(size = 1) {} }`. The bundle ended in a syntax error.
- 7bf3667: Lower a class with fields whose constructor never calls `super()`, such as one that returns another object. The build stopped with "Generic prepass output failed exact semantic identity validation".
- 959be19: Code that never runs no longer keeps other code in a bundle. What stands behind `return`, `throw`, `break` or `continue` is dropped, and dead branches such as `if (process.env.NODE_ENV !== "production") { … }` are folded before tree shaking also without `--minify`. `import { computed } from 'vue'` is less than 6 kB instead of 31, minified.

  `--minify` also drops unused names from declarations of several, such as `var a, b;`, not only from those of one.

  With `--minify` a class in a dead branch made the build fail (`Post-transform semantic graph refresh failed`), and an arrow function with a parameter in a dead branch switched off all folding for its file.

- 206ce4a: Declare the namespaces that a module exports. `export { ns } from "./b.js"`, where `b.js` has `import * as ns from "./a.js"; export { ns }` or `export * as ns from "./a.js"`, read a variable that did not exist (zod, csso). With `--splitting` the output named a variable without a declaration (`Export 'a_ns' is not defined in module`), and a module that is also opened with `import()` stopped the build with `MissingWrapperSymbol`.
- 5e4b939: `export default x` 에서 `x` 에 다시 값을 넣는 코드가 없으면 번들이 따로 변수를 만들지 않고 `x` 를 그대로
  씁니다. `lodash-es` 전체를 minify 한 번들이 약 6% 작아집니다.
- a698143: Keep an `export default function () {}` that `import()` or `require()` reads through another file, as in `import('d3')`.
- 050d572: `import()` 를 한 파일로 묶은 번들과 React Native 번들을 minify 할 때, 다른 모듈이 넘겨주기만 하는 default export 의 변수 이름(`_default$1`)도 줄입니다.
- b0050de: With splitting and CommonJS, IIFE, UMD or AMD output, `import()` of a file that only has a default export gives a namespace with `default`, and files that share such an export read it correctly. `import()` of a CommonJS file no longer fails with `__toESM is not defined`.
- 9fbefd5: Build `{ method() { return (a = b?.c) => a; } }` for ES5 again. An arrow function or a class inside of an object method could not have a default value with `?.`, `??` or a pattern: the build ended with "invalid transform semantic edit".
- 93ead4e: Build arrow functions with a default value, such as `(b = x) => b`, in loops of async functions and generators for React Native: `for (const x of list) { items.map((b = x) => b); await next(); }` was refused.
- 9452eaf: ES5 async/generator 상태 기계 안의 `using` lowering이 만든 wrapper temp와 참조를 생성 시점의 exact binding handle로 연결합니다 (#4819).
- 03c831e: Leave the name of a class field alone when a `define` has the same name. `class A { static __DEV__ = 1 }` with `--define:__DEV__=false` became `static false = 1`.
- 6e28516: A `define` stands for a global name only: `let __DEV__ = 3`, or `process.env.NODE_ENV` below an own `process` variable or import, are no longer replaced. `{ __DEV__ }` gets the value of the define, and a label of that name stays.
- b80e9cb: Leave the name of a `define` alone where it is written or deleted, as in `globalThis.__DEV__ = true` or `delete globalThis.__DEV__`, and where it is a property of another object. The output was `false = true`, a syntax error.
- a14b108: Watch mode notices a file that is deleted while a build runs. The output kept its code until the next save, also when another file with the same name takes its place.
- fcaa86c: Keep the semantic graph consistent when ES5 lowering moves destructured parameter bindings into the function body for functions with parameter expressions.
- 482af28: Importing an image or another file from a script no longer stops an app in `zntc dev`.
- 006d768: `watch()`, `--watch` and `zntc dev` no longer grow with every save. Whenever the module graph was discovered again, every CommonJS package in it was prepared once more and the old copy was kept. Without development mode that was every save. In `zntc dev` it was every save of an app with CSS Modules, Sass or PostCSS, because those apps are built from a copy of their files, and every save of a file that nothing imports. A small React app grew by 20 to 30 MB each time. 0.1.10 did not have this.
- f6441b1: 한 파일로 된 개발 번들(`devMode`)이 다른 모듈을 절대 경로 대신 번호로 부릅니다. React Native 예제 앱의 개발 번들이 30%(2.4MB) 작아지고 첫 화면이 조금 더 빨리 나옵니다. 스택 트레이스와 `__zntc_modules` 의 모듈 이름은 그대로 경로입니다.
- d1d9881: Start React Native apps faster in development. Every module of a development bundle has a function of its own now, because Hermes needs more time to compile a function the more variables it can see. The example app needs 0.38 s of CPU time to its first screen on React Native 0.85 instead of 0.64 s, and a large app 1.4 s instead of 4.8 s.
- 765f3eb: 개발 빌드에 코드 분할을 켜고 lazy 컴파일을 켜지 않으면 "EsmRuntimeFactoryNameMissing" 으로 빌드가
  멈추던 문제를 고쳤습니다. 이 조합은 파일 하나를 만드는 보통의 개발 빌드와 같습니다.
- af38652: With `--splitting`, the default of `import()` of a CommonJS file follows the same rule as a static import. For a file that sets `__esModule`, an ES module (`.mjs` or `"type": "module"`) got `exports.default`, often `undefined`, instead of `module.exports`.
- 15ce5f5: Preserve mutable export values that direct eval can change instead of inlining their initial constant values.
- 6cc89ae: 여러 ES 모듈이 같은 CommonJS 모듈을 import 할 때 번들이 그 모듈을 미리 한 번만 부릅니다. 지금까지는
  import 하는 파일 수만큼 `require_x();` 가 반복되어, 컴포넌트가 많은 React 앱의 번들이 커졌습니다.
- c105ec2: ES5 output: reading a `let`, `const` or class too early throws a `ReferenceError` again in a loop body that contains `yield` or `await` together with a `var`, `break`, `continue` or `return`. It gave `undefined`, or the value of the previous round.
- 29d5a52: Writing a bundle starts faster.
- c867ff0: Emotion CSS prop 변환에서 Unicode escape 표기만 다른 동명 lexical binding도 가져온 `css`를 가리는 shadow로 처리합니다.
- b5cc569: `zntc dev`에서 이미 불러온 빈 CSS 파일에 첫 규칙을 추가하거나 마지막 규칙을 지워도 페이지 상태가 유지됩니다. 일반 빌드에서는 이전처럼 빈 스타일시트를 내보내지 않습니다.
- f6dd9b2: Replace an entry without imports and exports in place when it calls `import.meta.hot.accept()`. The page was loaded again after the new code had run once.
- a321946: Accept the documented `zntc bundle <entry>` command, and report build errors as `file:line:column: reason` in the terminal, the overlay and the React Native error screen instead of `BundleFailed`.
- ea6e9eb: With an ES5 target, a function with parameter defaults may use `arguments` inside of a block, a loop or a `switch` again. The build failed with "Post-transform semantic graph refresh failed", for example for three and vue.
- f73f2a8: ES5 번들러가 lexical capture 바인딩에 정확한 SymbolId를 유지하도록 수정합니다 (#4819).
- 7d609e6: `--target=es5` 번들이 작아졌습니다. 다른 파일의 `const`·`let`·`class` 를 초기화 전에 읽는지 검사하는 코드는
  서로 import 하는(순환) 파일과 그 파일이 부르는 파일에만 남고, 읽는 곳이 없는 헬퍼는 넣지 않습니다.
  `lodash-es` 전체를 minify 하면 180KB 에서 99KB 가 됩니다.
- 79a3676: Lower `let`, `const` and patterns in the `case` of a `switch` that stands in a loop of an async or generator function. The compiler stopped with "invalid transform semantic edit: InvalidSymbol".
- ad2d754: Lower a single file to ES5 that has an `export default` without a name and an async or generator function with functions inside. The compiler stopped with "generator storage lost an exact statement owner".
- f79dfff: `--target=es5` 에서 async generator 안의 `for await` 이 런타임에 터지던 문제를 고쳤습니다 (#4707).

  ```js
  async function* mid() {
    for await (const v of [1, 2]) yield v * 10;
  }
  // es5: TypeError: Cannot read properties of undefined (reading 'done')
  ```

  es5 에서 async generator 의 안쪽은 **동기** generator 라, "await" 과 "yield" 가 `[4, x]` 라는 같은 op 로 나갑니다. 둘을 가르는 건 값이 `__await(…)` 로 감싸였는지 뿐인데, `for await` 다운레벨은 state machine 을 **만드는 도중에** 새 await 을 만들어 그 포장 시점을 놓쳤습니다. 감싸지 않으면 `__asyncGenerator` 가 그 값을 소비자에게 내보낼 yield 로 처리해 `_state.sent()` 가 `undefined` 가 됩니다.

  평범한 async 함수의 `for await`(`__async` 경로)은 raw yield 를 쓰므로 그대로입니다. es2015 이상 타겟은 안쪽이 네이티브 generator 라 영향이 없습니다.

- d8758cf: With an ES5 target, `for (const x of list) switch (x) { … }` with a function in the `switch` no longer stops the compiler, as it did for marked.
- 33a7378: es5 generator/async 함수 안의 `for…of` 가 조기 종료할 때 iterator 를 닫지 않던 문제를 고쳤습니다 (#4714).

  ```js
  function* src() {
    try {
      yield 1;
      yield 2;
    } finally {
      console.log('closed');
    }
  }
  function* g() {
    for (const v of src()) {
      if (v === 1) break;
      yield v;
    }
  }
  // 네이티브: closed   /  이전(es5): 아무것도 출력되지 않음
  ```

  `break`·`return`·`throw`·라벨 붙은 바깥 `break`·일시정지 중 `gen.return()`/`gen.throw()` 로 루프를 빠져나가면 이제 `iterator.return()` 을 부릅니다. 스펙(IteratorClose)대로:
  - 정상 완료나 `next()` 자체가 던진 경우에는 닫지 않습니다.
  - `return` 메서드가 없으면 건너뜁니다.
  - 본문이 던진 에러는 `return()` 이 던진 에러보다 우선합니다.

  일반 경로(`es2015_for_of`)와 같은 try/catch/finally 구조라, es5 산출물이 generator 안 `for…of` 마다 조금 커집니다(실측 라이브러리 기준 수백 B~1.7KB, minify 시 약 절반).

- 3ca120a: `--target=es5` 에서 generator 안의 `for…of` 가 비배열 iterable 을 돌 때 **조용히 아무것도 내보내지 않던** 문제를 고쳤습니다 (#4709).

  ```js
  function* src() {
    yield 1;
    yield 2;
  }
  function* outer() {
    for (const v of src()) yield v;
  }
  [...outer()];
  // es5: []   ← 에러도 경고도 없이 빈 결과
  ```

  `yield` 를 품은 `for…of` 는 상태 기계로 접히는데, 그 경로만 `_arr[_i]` / `_arr.length` **인덱스 루프**로 고정 변환하고 있었습니다. `.length` 가 없는 Set·Map·generator·커스텀 iterable 은 첫 비교에서 루프가 끝납니다(배열과 문자열만 우연히 동작). 이제 `__values()` + `next()/done` 으로 돕니다 — `yield*` 가 이미 쓰던 것과 같은 헬퍼입니다.

  `for…in` 은 키 수집 의미라 기존 경로를 그대로 씁니다.

- 6ccf433: Fix ES5 bundles where block-level bindings of strict modules (block functions under Annex B, and `let`/`const`/`class` lowered to `var`) overwrote another module's top-level binding or shadowed an import in scope-hoisted or wrapped output (including React Native).
- 65bde0c: `--target=es5` 에서 라벨 스코프가 끝나는 자리에 `yield` 가 오면 **그 값이 두 번 방출되던** 문제를 고쳤습니다 (#4718).

  ```js
  async function* g() {
    B: for await (const v of [1, 2]) {
      C: {
        if (v === 1) break C;
        yield 'b' + v;
      }
    }
    yield 'end'; // ← es5 에서 두 번 나왔다
  }
  ```

  상태 기계는 라벨 스코프 끝에 `nop` 을 넣어 라벨을 표시합니다. 그 자리에 이미 다른 라벨(예: `try` 영역 종료)이 있으면 두 라벨이 같은 위치를 가리켜 `case 14: case 15: return [4, v]` 가 됩니다. `__generator` 의 `yield`(op 4)·`yield*`(op 5)는 재개 위치를 **현재 라벨 + 1** 로 잡으므로, 14 로 진입하면 재개가 15 = 같은 yield 가 되어 값이 한 번 더 나갑니다.

  이제 빈 case 뒤에 yield 가 오는 경우에만 명시 점프를 넣어 라벨과 실행 위치를 맞춥니다. 해당하지 않는 코드의 출력 크기는 그대로입니다(실측: 해당 지점만 +13B, 나머지 0B).

- f8d2fd0: `--target=es5` 에서 라벨 붙은 `for await` 의 `continue <label>` 이 **바깥 루프를 끊던** 문제를 고쳤습니다 (#4710).

  ```js
  async function* g() {
    outer: for await (const a of [1, 2]) {
      for await (const b of ['x', 'y']) {
        if (b === 'y') continue outer;
        yield a + b;
      }
    }
  }
  // 네이티브: 1x, 2x  /  es5(이전): 1x   ← 바깥 루프가 한 바퀴 만에 끝남
  ```

  상태 기계의 라벨 처리에서 **`for await` 만 "루프"로 분류되지 않아** `continue` 대상이 없었고, `continue` 가 `break` 로 떨어졌습니다. 동기 `for…of` 를 가로지르는 라벨은 정상이었습니다. `break <label>` · `try/finally` · `switch` 와의 조합, 평범한 async 함수 안에서도 동일하게 고쳐집니다.

- d07f8f6: es5·Hermes 에서 루프 **본문**에서 선언한 `let`/`const`/`class` 를 클로저가 캡처하면 모든 클로저가 마지막 값을 보던 문제를 고쳤습니다 (#4743).

  ```js
  const fns = [];
  for (var i = 0; i < 2; i++) {
    const v = i * 10;
    fns.push(() => v);
  }
  fns.map((f) => f()); // 네이티브: [0, 10]   /  이전(es5): [10, 10]
  ```

  - 반복별 추출(`_loop`)이 루프 헤더의 `let` 이 캡처될 때만 켜지던 것을 본문 선언까지 넓혔습니다. while / do-while 은 추출 경로가 없었는데 새로 추가했습니다. generator/async 안에서는 catch 파라미터도 포함합니다.
  - 루프 본문을 함수로 뽑을 때 본문의 `var` 가 그 함수 안에 갇혀 루프 밖에서 `ReferenceError` 가 나던 문제도 함께 고쳤습니다(바깥으로 끌어올림).

- 1bafe73: `--target=es5 --minify` 에서 `for await` 이 들어간 `try/catch` 가 `ReferenceError: _e is not defined` 로 죽던 문제를 고쳤습니다 (#4703).

  ```js
  async function f() {
    try {
      for await (const v of xs) use(v);
    } catch (e) {
      handle(e);
    }
  }
  // es5 + minify: ReferenceError: _e is not defined
  ```

  es5 상태 기계는 `catch (e) {…}` 를 `case N: e = _state.sent();` 로 접는데, catch 의 **바인딩** 노드를 그대로 대입 좌변에 재사용하고 있었습니다. 좌변은 선언이 아니라 **참조**입니다. 소스에서 온 catch 파라미터는 스코프 분석이 이미 등록해 둬서 우연히 해석되지만, 트랜스포머가 합성한 temp(`for await` 의 `_e`)는 분석 이후에 만들어져 해석되지 않습니다 → minify 때 호이스트된 `var` 선언만 리네임되고 좌변은 원래 이름으로 남았습니다.

  minify 없이는 이름이 그대로라 드러나지 않았고, es5 에서만 발생합니다.

- 7ecaae6: With an ES5 target, private names such as `#h` or `#loop` no longer clash with variables that the compiler makes. The build failed with "Generic prepass output failed exact semantic identity validation", for example for lru-cache and for cheerio in Node.
- 03f6cd9: With an ES5 target, a class that reads a private name in the head of a `switch`, such as `switch (this.#kind)`, no longer stops the compiler. This is why cheerio could not be built for Node.
- 9cc1bd7: `--target=es5` 번들이 ES5 엔진에서 파싱되지 않던 문제를 고쳤습니다 (#4630).

  사용자 코드 다운레벨(arrow→function, class→IIFE, spread→`Object.assign`)은 정상이었지만, 번들러가 직접 붙이는 **interop 표면 네 곳**이 타겟을 보지 않고 항상 ES6 문법을 냈습니다.
  - **런타임 헬퍼** — `__commonJS` `__esm` `__copyProps` `__toESM` `__export` `__toCommonJS` 의 화살표
  - **모듈 래퍼 헤더** — `__commonJS({ "id"(exports, module) { … } })` 의 객체 단축 메서드
  - **`__export` getter** — `name: () => value`
  - **동적 import 재작성** — `Promise.resolve().then(() => …)`

  원인은 ES5 변종 선택이 `configurable_exports`(React Native/Hermes 플래그)에 얹혀 있던 것입니다. RN preset 이 `target: 'es5'` 를 하드코딩해 실무상 es5 ⟺ RN 이었기 때문인데, **RN 이 아닌 es5 사용자**에겐 화살표가 그대로 나갔습니다. 이제 문법 축(`unsupported.arrow` / `unsupported.object_extensions`)과 의미 축(`configurable_exports`)을 분리하고, 빠져 있던 조합(function 문법 + non-configurable)의 헬퍼 변종을 채웠습니다.

  React Native 산출물은 **바이트가 동일**합니다(실측 확인) — RN 은 `configurable_exports` 로 이미 function 문법 변종을 쓰고 있었습니다. es2015 이상 타겟의 산출물도 그대로입니다.

- b7939d3: es5·Hermes 에서 generator/async 함수 안의 catch 파라미터와 블록 스코프 바인딩이 바깥 동명 변수를 덮던 문제를 고쳤습니다 (#4712).

  ```js
  const err = 'OUTER';
  function* g() {
    try {
      yield 1;
      throw new Error('A');
    } catch (err) {
      err = new Error('B');
      yield 'rec';
    }
    console.log(err); // 네이티브: OUTER   /  이전(es5): Error: B
  }
  ```

  상태 기계가 catch 파라미터·중첩 블록 `let`/`const`·루프 헤더 `let` 을 원래 이름 그대로 함수 최상단 `var` 로 끌어올려 블록 스코프를 잃었습니다. 이제 고유 이름(`err$1`)으로 바꿔 올립니다. 함께 고친 것:
  - `yield` 없는 평범한 catch 의 파라미터까지 끌어올리던 문제
  - 구조분해 catch 파라미터(`catch ({ message })`)의 es5 문법 잔존과 minify 이름 불일치
  - 구조분해 기본값 분기가 리네임된 이름을 속성 키로 쓰던 문제(`_a.message$1`)
  - 기본값이 붙은 중첩 패턴(`{ b: [c] = d }`)이 es5 에서 낮춰지지 않던 문제

- c776591: `--target=es5` 에서 generator/async 함수 안의 루프가 `let`/`const` 의 **반복별 바인딩**을 잃어 클로저가 전부 마지막 값을 캡처하던 문제를 고쳤습니다 (#4716).

  ```js
  function* g() {
    const fns = [];
    for (let i = 0; i < 3; i++) {
      fns.push(() => i);
      yield i;
    }
    fns.forEach((f) => console.log(f()));
  }
  [...g()];
  // 네이티브: 0 1 2   /  es5(이전): 3 3 3   ← 에러 없이 값만 틀림
  ```

  `yield`/`await` 이 있는 함수는 상태 기계로 접히면서 지역 변수를 함수 최상단 `var` 로 호이스트합니다. 그때 반복별 바인딩이 사라집니다. 일반 경로는 본문을 `_loopN` 함수로 추출해 이를 복원하는데, 상태 기계 경로는 본문에 `yield` 가 있어 평범한 함수로 뽑을 수 없었습니다. 이제 **generator 로 뽑고 `yield*` 로 위임**합니다(`[5, __values(_loopN(x))]`) — `yield*` 의 값이 `_loopN` 의 return 값이라 `break`/`continue`/`return` 신호도 그대로 실려 옵니다.

  `for`·`for…of`·`for…in` 모두, generator 와 async 함수 모두 해당합니다. 클로저 캡처가 없으면 추출하지 않으므로 기존 출력은 그대로입니다.

  ⚠️ 라벨 붙은 `break`/`continue` 가 바깥 루프를 겨냥하는 경우는 아직 추출하지 않습니다(라벨×es5 는 #4710 에서 별도로 다룹니다).

  `--minify` 에서 합성 temp(`_loopN`, `_ret`)의 대입 좌변이 리네임에서 빠져 `ReferenceError` 가 나던 문제도 함께 고쳤습니다.

- f7ea0ee: `--target=es5` 로 파일 하나를 만드는 번들에 넣는 초기화 검사 헬퍼(`__tdz`)를 3.2KB 에서 0.3KB 로 줄였습니다.
  파일을 여러 개 만드는 출력만 모듈마다 상태를 기억하는 긴 헬퍼를 씁니다.
- 60de5d5: `--target=es5` 에서 일부 자리의 `yield` 가 추출되지 않아 **산출물이 파싱조차 되지 않던** 문제를 고쳤습니다 (#4721).

  ```js
  function* g() {
    const o = { ['k' + (yield 1)]: 2 }; // 객체 리터럴 computed key
    obj[yield 'k'] = 1; // computed 멤버가 대입 좌변
    for (let i = yield 'i'; i < 2; i += yield 'u') use(i); // for 의 init / update
  }
  // es5(이전): SyntaxError: Unexpected strict mode reserved word
  ```

  추출되지 않은 `yield` 가 `__generator` 콜백(평범한 함수) 안에 raw 로 남아 번들 전체가 로드되지 않았습니다. 원인은 세 가지였습니다 — computed key 를 감싸는 노드를 순회하지 않음, 대입문이 **우변만** 검사, `for` 가 **본문과 조건만** 검사.

  클래스의 computed 메서드 키(`class { [yield k]() {} }`)는 클래스 lowering 층의 문제라 #4723 에서 따로 다룹니다.

- 9a0c1ec: A file that is converted to CommonJS on its own exports names like `\u0061bc` as `abc`. They were written with their escapes.
- 9725fa3: Unicode escape 표기를 사용한 import/export 식별자도 같은 이름으로 번들 연결합니다.
- ef5d56f: Worklet 메서드 이름과 캡처 변수 이름이 Unicode escape 표기만 다르게 같은 JavaScript 식별자인 경우, factory 지역 변수가 캡처를 가리지 않도록 했습니다. 합성 이름의 충돌 검사도 escaped 표기와 일반 표기를 같은 식별자로 비교합니다.
- 614e801: ES5 class declaration과 class expression의 generated `_super` parameter에 exact `SymbolId`와 사용 위치별 reference scope를 연결합니다. `_super`라는 사용자 변수와 겹치는 별칭에서도 번들러 rename과 semantic reference graph가 같은 parameter를 가리킵니다 (#4819).
- 2e0cd14: Preserve producer-selected symbol identities for generated aliases instead of resolving numeric name suffixes to shadowing bindings.
- 8b157ad: Honor an explicit entryErrorGuard false in the native API while keeping the React Native default when the option is omitted.
- 7239448: Run the CommonJS module of `export * from './x.cjs'` when the module around it is first used. It ran while the bundle was still being set up, so `import('vue')` lowered to ES5 failed with "\_\_tdz is not a function".
- b1b834e: `export { name } from "./file"` and `import x from "./barrel"` are errors when the name does not exist. A name that a file only passes on was not checked, so the bundle used a variable that nobody declares. `export *` never passes the default on, as in Node; `import x from "@apollo/client"` took a default that is not there. In TypeScript, types that a file passes on without `type` are left out, also types of JavaScript packages.
- e410674: `import * as X from './y'; export { X }` 로 내보낸 네임스페이스를 `require()` 로 불러오면 `ReferenceError: X is not defined` 로 죽던 문제를 고쳤습니다.

  React Native 0.83 의 `AppRegistry` 가 이 모양이라, `import { AppRegistry } from 'react-native'` 를 쓰는 앱이 시작하지 못했습니다.

- 1261c2e: Keep all names of a namespace that an entry exports. With `--minify`, `import * as ns from "./a.js"; export { ns }` exported an empty object, or only the names that the bundle itself reads.
- 37e4174: Release builds with many CommonJS or React Native modules are written faster.
- 97bd9f3: Minified release builds with many modules are written a little faster.
- 4cc7798: With `--format=cjs`, `import styled from "styled-components"` of an external package gives its default export. For packages that were compiled from ES modules (`__esModule`) it was the object with all exports, so `styled.div` was undefined. `import * as all` has a `default` now, as in Node.
- da296dc: With `--format=cjs`, names that are imported from an external package show the value that the package has now. `import { count } from "pkg"` was copied into a variable when the file started. The output reads `import_Pkg.count` at every use, and the default as `value.default`.
- 94983d8: Preserved modules no longer write an empty file for every external package.

  `export { name } from "pkg"` of an external package in an IIFE gives the same error as an import does, unless `globals` names its variable. The value was undefined.

- 517dd50: Stop emitting `var React$1 = React;` style aliases in UMD/AMD/IIFE bundles when a default or namespace import of an external already has the factory parameter's name.
- 4d49e30: Module Federation 호스트의 소스맵이 올바른 위치를 가리킵니다. 번들 앞에 붙는 연결 코드와 다시 쓴 `import("remote/…")` 만큼 열이 밀리지 않아, 첫 줄의 스택 추적이 엉뚱한 곳을 가리켰습니다. `sourcemapMode: "inline"` 의 맵도 같습니다.
- a01c3e4: Apps with large CommonJS files are built a little faster.
- 9d8163f: Transforming a file takes less time.
- ff5dd93: Files are transformed faster, above all with minification. A file in which minification finds nothing to shorten no longer costs the whole step.
- 4d080ea: Build classes for targets from es2015 to es2019 again when the value of a field uses `??`, `?.` or `??=`, as in `mode = this.config.mode ?? 'auto'`. The build stopped with "InvalidSymbol".
- 7e2b630: Read the right variable in a field initializer when the constructor has a variable of the same name in a block or a loop: `class C { z = x; constructor() { { let x = 1; } } }` gave `undefined` in ES5 and React Native. For React Native a variable, parameter or function of that name in the constructor itself stopped the build.
- 0599c14: Find files with spaces, Korean or other non-ASCII characters and `%` in their names, in `dev`, `preview` and `--serve`, and write addresses that lead to them into HTML, CSS and bundles.
- 177fe1a: Keep the files behind a namespace. In React Native release bundles `import * as data from "./data.json"` could be an empty object, and with `--splitting` a file that is opened with `import()` could export a namespace that was never declared.
- 41c968d: `watch()`가 도는 동안 `require()`하던 ES 모듈을 지웠다가 다시 쓰면 `EsmRuntimeFactoryIdentityInvalid`로 실패하던 문제를 고쳤습니다.

  이런 파일에 필요한 공용 함수는 한 모듈이 맡습니다. 그 모듈이 빠진 사이에 다른 모듈이 맡았는데, 돌아온 모듈도 계속 자기 것이라고 해서 둘이 됐습니다. 0.1.10에는 없던 문제입니다.

- 27fc092: Notice a new file that an import would find instead of the one it uses, while `watch()` or the dev server runs: `Button.ios.js` or `Button.ts` next to `Button.js`, a file next to a folder with an index, or a file at an earlier target of `paths`. Only a restart helped before. Deleting the file goes back to the old one.
- 562d80e: Minified builds take a little less time for files that have no `const` or `let`.
- a4a1d54: Leave out what a file with `"sideEffects": false` imports when nothing of the file itself is used. `import { mean } from 'd3'` had `d3-transition` and all that it needs in the bundle.
- e04e27a: The first build takes a little less time: about 6 % less CPU time for a minified web app and 5 % for a React Native release.
- fff3ecd: The first build is faster and needs less memory. Since 0.1.10 both had become several times worse.
- ab4deb3: `process.env.NODE_ENV` 같은 조건을 접을 때 남는 쪽이 함수 호출이면, 그 파일의 안 쓰이는 문장이 모두 출력되고
  그 문장만 쓰는 import 는 빠지던 문제를 고쳤습니다. Redux Toolkit 이 "weakMapMemoize is not defined" 로
  멈추지 않고, 번들도 작아집니다(`configureStore` 하나: 30KB → 8KB).
  `--preserve-modules` 는 이제 `--minify` 없이도 안 쓰이는 문장을 출력하지 않습니다.
- 66a62f3: `for await` 루프 변수의 반복별 바인딩과, es5 에서 클로저로 추출된 루프의 라벨 처리를 고쳤습니다 (#4722).

  **`for await` 캡처 (es2015~es2017, es5)**

  ```js
  for await (const s of src()) fns.push(() => s);
  // 네이티브: a b   /  이전(es2015~es2017·es5): b b
  ```

  `let`/`const` 가 네이티브인 타겟에서도 루프 변수를 `var` 로 내려 바인딩이 하나로 합쳐졌습니다. 이제 원래 종류를 유지하고, es5 에서는 루프 본문을 반복마다 호출되는 함수로 뽑습니다.

  **라벨 (es5 — 동기 코드 포함)**

  루프 안에서 클로저가 루프 변수를 캡처하면 본문이 `_loop` 함수로 추출되는데:
  - 그 안의 `continue OUT`/`break OUT` 이 **함수 전체를 빠져나갔습니다**(바깥 루프가 추출되지 않은 경우).
  - 본문 **안에서** 정의된 라벨로의 정상 점프까지 바깥 신호로 바뀌었습니다.
  - 추출로 블록이 된 클래식 `for`/`for-in` 에 라벨이 붙지 않아 `continue OUT` 이 문법 오류가 됐습니다.

  **그 밖에**
  - generator 안에서 `for await` 본문의 `for…of` 가 캡처할 때 raw `yield` 가 남아 산출물이 파싱되지 않던 문제
  - 중첩 async 함수가 바깥의 임시 변수 선언을 지워 `_loop is not defined` 가 나던 문제
  - 라벨 스코프 끝 뒤에 문장이 오고 그다음 `yield` 가 오면 그 구간이 두 번 실행되던 문제(#4718 의 남은 경우)

- ab03f48: Compile `for await (const item of source())` in an async generator for ES2015 to ES2017 when the part behind `of` reads a name that no file declares, such as `Symbol` or `fetch`. The file was refused with ZNTC0300 or `TransformError`.
- d39646b: for-await 제어·정리 구문의 스코프와 참조를 실제 출력 노드 생성 시점에 연결합니다.
- 02d2845: for-in 수집·제어 참조의 심볼과 스코프를 실제 출력 노드 생성 시점에 연결합니다.
- e86ca3e: Create for-of cleanup scopes and references together during lowering.
- 8b797f5: React Native 이미지의 `@1.5x` 와 `@0.75x` 파일을 찾습니다. `logo@1.5x.png` 만 있으면 `require('./logo.png')` 가 모듈을 찾지 못했고, 다른 배율과 함께 있으면 그 파일만 빠졌습니다. 이미지의 크기는 Metro 처럼 배율로 나눈 값에서 소수점 아래를 버리지 않습니다(가로 101px 인 `@2x` 파일은 50.5).
- 147297d: Give a function in the head of a `for (let …)` loop the variables of its own iteration in ES5 and React Native output, as one in the body has them. `for (let i = 0; i < 2; list.push(() => i), i++)` gave every function the last value. The same goes for functions in the pattern of `for (const [a, get = () => a] of list)`, for ES5 output of `for (const [a] in object)` with a function in the body, and for loops inside of loops.
- ae0844b: Build functions such as `function field({ onChange = (event = {}) => event }) {}` for ES5: a default in a parameter pattern that is itself a function with a default or a pattern. The build stopped with "Post-transform semantic graph refresh failed".
- 239b1ef: Attribute transform-generated references (such as a classic JSX factory call) to their top-level statement during tree shaking, so a module-local JSX factory like `const h = ...` is no longer removed from non-entry modules.
- 24f127a: Keep callback-local temp bindings connected to their producer through hoisting.
  - The transformer now carries the exact binding node by allocator slot instead of finding it later by matching a name span.
  - This keeps callback reference identity intact when class-super and object-home temps are hoisted.

- 8fd68b7: Keep generator statement-coordinate projection separate from generator-storage publication authority when top-level helpers are prepended.
- 62a1802: Preserve generator block function identities and Annex B assignment timing across suspension, including parameter-to-body variable copies.
- 158495f: Fix a crash (`invalid transform semantic edit: InvalidScope`) when lowering a generator or async function to ES5 whose extracted loop body declares a strict-mode block function that is referenced outside itself.
- 4bfba91: Preserve exact SymbolId and deferred wrapper ownership when generator var hoisting sees an existing state binding (#4819).
- 75c5df5: Fail closed when a generator wrapper temp has no exact symbol identity instead of resolving it by name.
- d9f3313: Read the real global when lowered private fields need `WeakMap` or the value of a `define` names one (`Math.max(a, b)`), also if another file of the bundle has a top-level variable with that name.
- 8c7f61c: 이름이 아주 많은(약 7만 개부터) React Native 개발 번들을 `minify` 하면 다른 모듈이 오류 보고 함수의 짧은
  이름 `$zg` 를 받아 앱이 아무것도 그리지 못하던 문제를 고쳤습니다.
- 5ee92d6: Keep the `#!` line of an entry as the first line of its bundle in every format, and drop those of other modules. Source maps are right again when a directive like `"use strict"` is moved to the top of a file.
- 181f9d3: Give a split file a new name whenever its contents change. The hash in the name left out the names of the chunks that a file imports, so after a change in a lazy page the entry had other contents under the same name. A browser with the old entry in its cache then asked for a page that was no longer on the server. The names of all files that import another chunk change once with this version.
- 62b995e: Lower a `while` or `do` loop in a block of an async or generator function, next to a class that uses its own name, when a function in the loop uses its variables. The build stopped with "Generic prepass output failed exact semantic identity validation".
- 017da22: Keep runtime helpers that other helper bodies reference on their fixed names when minifying identifiers, so a shortened helper name can no longer be shadowed by a helper-local variable (fixes async generators throwing `Right-hand side of 'instanceof' is not callable`).
- 0a4db6e: A bundle with an ES5 target no longer fails with "Identifier '\_\_values' has already been declared" if a package brings a function with the name of a runtime helper, as tslib does. This is why `require('@apollo/client')` did not work.
- c58f2d5: Persist exact HMR runtime role identities through semantic caches and restore them without matching symbol names.
- a0d22d5: 개발 서버에서 다른 파일을 import하는 모듈을 저장해도 앱이 깨지지 않습니다.
  - 웹: 앱의 다른 컴포넌트를 import하는 컴포넌트를 저장하면 `Title is not defined` 오류와 함께 화면이 비었습니다.
  - 웹: CommonJS 파일을 다시 내보내는 파일이나 `target: es5`로 만든 파일을 저장하면 페이지가 새로고침됐습니다.
  - React Native: 클래스나 async 함수가 있는 파일을 저장하면 상태를 잃고 앱 전체가 다시 시작됐고, 한 파일에 export를 추가한 뒤 다른 파일을 저장하면 `__initialized$2 is not defined` 오류가 났습니다.

  이제 개발용 번들은 import한 값을 그 모듈의 exports 객체에서 읽습니다. 저장한 모듈의 새 값은 먼저 실행된 코드에도 보입니다. 개발용 번들이 조금 커집니다(React Native 예제 앱에서 약 4%).

- f00e3f0: Bind deferred generated temps by their exact allocation identity instead of same-name scope lookup (#4819).
- 07f5446: - `import.meta.hot` works in modules that import something. There it was an empty object in development, so `accept`, `dispose` and `data` had no effect.
  - `import.meta.hot.accept("./dep", callback)` and the form with a list work. The dependency runs again and the callback receives its new exports. A module that accepts its dependencies no longer accepts itself with that call.
- f0b3bcf: Files with many names are read a little faster.
- ddd0cab: `import()` of a file in the same chunk of a split build gives all exports of that file, and their current values. Names that the file exports from other files were missing.
- b884721: Run a file that is opened with `import()` and also read with `require()`. With `--splitting`, and with `--preserve-modules` as ES modules, its code never ran and its exports were `undefined` (`m.default is not a function`). The same happened to every `import()` of a split React Native build and to exposed files of a federated build.
- 522aa73: Run the file that `import()` opens in a package with `"sideEffects": false` again, also when it exports nothing. With `splitting` and `preserveModules` its statements were missing. The same holds for a file whose whole namespace is read.
- 8b7bbb7: 개발 중에 `import()` 가 있는 파일을 저장한 뒤에도 그 `import()` 가 동작합니다. 예전에는 갱신된 코드가 서버에 없는 파일을 요청하거나(웹) 앱의 변수를 찾지 못했습니다(React Native). 새 파일을 `import()` 하거나 아직 불러오지 않은 파일을 고쳐도 됩니다.

  `--bundle --dev` 와 `devMode` 빌드도 파일을 나누지 않으면 `import()` 대상을 번들에 함께 담습니다.

- 4e37337: 누락된 import의 값 사용 진단을 로컬 AST anchor의 정확한 SymbolId로 판정합니다. 손상된 이름별 scope map이나 이전 참조가 다른 바인딩의 진단을 숨기거나 잘못 발생시키지 않도록 합니다.
- 1947c54: ESM이 아닌 출력에서 `import.meta.hot.accept()`처럼 `import.meta`로 시작하는 문장이 문법 오류가 되던 문제와, `() => import.meta`가 `undefined`를 돌려주던 문제를 고쳤습니다. React Native 번들은 이런 파일이 하나만 있어도 실행되지 않았습니다.
- 852197f: Bundle the files that `import.meta.glob()` finds. They used to be left out, so the output failed as soon as it loaded one. Each call follows its own options, lists of patterns, exclusions and `query` work, and a call that cannot be expanded is the error `ZNTC0206`.
- afcaa16: `import()` 나 `require()` 로 같은 파일에 담긴 ES 모듈도 ES 모듈 출력에서 `import.meta` 를 그대로 씁니다. 예전에는 `import.meta.url` 이 `require("url")` 과 `__filename` 으로 바뀌어 `require is not defined` 로 멈췄습니다(`css-tree`). 코드 분할에서 `createRequire` 를 쓰는 파일이 여럿이면 같은 변수를 두 번 선언하던 문제도 고쳤습니다.
- 79879e9: `import.meta.url` is the address of the page or script in every module of a development build for the browser. In modules that import something it was an empty string, so `new URL("/api", import.meta.url)` failed there. Saving a module that uses it, or a `new URL()` with an asset or a worker, updates the page instead of loading it again. The same holds when a module takes `import.meta` as an object: `const { url } = import.meta`.
- e2a3a03: `import()` 나 `require()` 로 불러온 ES 모듈이 import 하는 모듈을 소스에 적힌 순서대로 실행합니다. 이름을 가져오는 import 가 `import './setup'` 보다 먼저 실행되어, 먼저 준비되어야 할 전역 설정이 늦었습니다.
- b25921c: `import()` in a single file bundle keeps all members of a CommonJS module that the bundle also imports by name, and the members that a barrel re-exports from CommonJS modules. Tree shaking removed their assignments, so they were `undefined` or an empty object. `import()` of a package like `react-is` or `prop-types`, whose `package.json` says `"sideEffects": false`, was empty for the same reason.
- 29c91a7: 증분 그래프에서 import 대상이나 export가 사라지거나 namespace import로 바뀌면 이전 빌드의 source SymbolRef를 제거합니다.
- 7042ce7: Give each file its own default of a CommonJS package. A package that was compiled from ES modules (it sets `__esModule`) has two answers for `import x from "pkg"`: `.mjs` files and packages with `"type": "module"` get `module.exports`, as in Node.js, other files get `exports.default`. With `splitting`, `import()`, and defaults or namespaces that one file passes on to another, all files got the answer of the one that was read first. So `x` could be the object around the default ("x is not a function", or an undefined component in React) as soon as a second package imported the same file in the other way. Which file was read first also depended on the number of threads, so a build with `--jobs=4` could differ from one with `--jobs=16`.
- 0ce8d32: Import a name of an external package through another file. `import { useState } from "./react.js"` with `export { useState } from "react"`, `export * from "react"` or `export * as React from "react"` in that file ended with `useState is not defined`. An entry that passes such names on exports them now in every format, and only its own.
- dcb8d0f: Emit the standalone ES5 extends helper with its semantic symbol name.
- 08faecf: ESM interop 런타임의 helper 및 내부 binding SymbolId를 typed semantic cache에 보존합니다. Module 편의 필드가 초기화되어도 이름으로 ID를 재검색하지 않으며, 필요한 canonical 역할이 사라지면 명시적으로 실패합니다.
- 2065f8d: Read every exported variable through `import * as ns` in preserved CommonJS files. With `--minify` or a target below ES2015, all but the first of neighbouring `export const` declarations were `undefined`, without an error.
- 6a2e90e: Keep JSON modules in the output of `--splitting`, `--preserve-modules` and `zntc build`, where every import of one ended in `ReferenceError: _default is not defined`. With `--preserve-modules` a JSON module becomes `data.json.js`, `import("./data.json", { with: { type: "json" } })` works in every bundled output, and a file keeps all exports it declares, also with `--minify`.
- 4e31dac: Start apps with lazy routes when JSX is `automatic`. With `--splitting` the JSX runtime went into a shared chunk that did not pass it on, and the page stopped with `ReferenceError: require_react_jsx_runtime is not defined`.
- 259209d: `--minify` works again for files with JSX that stays JSX (`--jsx=preserve`, and the native program without `--jsx`). They stopped with "Generic prepass output failed exact semantic identity validation". In a single file, components no longer get lower-case names there: a lower-case tag is an HTML element.
- 5865c17: Write only the jumps that occur when the body of a loop becomes a function for ES5. `break` to the label of a block, as in `found: { for (const x of list) { keep(() => x); if (x) break found; } }`, gave a syntax error.
- 53ab005: Keep the calls in an expression whose value nobody uses. `const root = createRoot().element` disappeared with its call when `root` was unused, and so did a call in the arguments of one marked with `/* @__PURE__ */`, in a computed key and in a static field of a class. Unused values with a type (`{ … } as const`, `satisfies`) and template strings are dropped now.
- 0eb8b87: 개발 서버에서 문법 오류를 저장했다가 고쳐도 앱의 상태가 남습니다.

  예전에는 빌드가 한 번 실패하면 다음 성공이 전체 새로고침이 되어 입력하던 내용이나 화면 위치를 잃었습니다. 이제 고친 모듈만 갱신합니다. `watch()`의 `onRebuild`와 `--watch-json`도 이때 `graphChanged` 대신 `updates`를 알립니다. 실패한 동안 `package.json`, `tsconfig.json`, polyfill 같은 다른 입력이 바뀌었거나 모듈이 늘거나 줄었으면 전과 같이 전체를 새로 읽습니다.

- a0ec7e7: Lower a class with a computed key in front of a private name for ES5 when the variables for both would get the same name, as in `class { [key]() {} #b() {} }`. The process ended with "DuplicateBinding", for example for `lru-cache` 11.
- b12c43c: With the disk cache, a file with `import type` and `module.exports` keeps its exports in the second build. Files with `import.meta` are now read from the cache as well.
- 272d25a: ES5 and React Native: build a class with methods that uses the variable of a loop with `yield` or `await`, as in `for (const item of list) { class Row { static key = item; draw() {} } await show(Row); }`. The build stopped with "Generic prepass output failed exact semantic identity validation".
- 51a241d: Files with many thousand declarations are analyzed many times faster. A file of 20,000 functions and variables took 1.7 seconds and now takes less than 0.1.
- 1441748: Resolve packages whose `package.json` is larger than 1 MiB, such as icon packages that list every icon in `exports`, and import JSON files larger than 10 MiB. Both were treated as missing or unreadable.
- dc503b9: Keep late-named ES5 helpers (`_super`, `_state`, `_newTarget`) correct when the source already declares the same name: the internal staging spelling now avoids source bindings, fixing runtime errors in lowered static `super` calls and generator loops, a `DuplicateBinding` crash in constructors, and restoring distinct final names for `new.target` captures.
- 3a4cf72: `zntc dev --lazy`가 HTML에 연결한 스타일시트를 스크립트에서 한 번 더 불러와 뒤에 적용한 테마를 덮어쓰던 문제를 고쳤습니다.
- b1052bf: Keep same-named variables in separate modules distinct when loading a route with `zntc dev --lazy`. This fixes a crash in applications using `z.string().max()` from Zod.
- 130296a: Restore hot-reload runtime names before parallel compilation of large chunks in `zntc dev --lazy`. This prevents workers from modifying the shared name table at the same time.
- a0de433: Load the style sheets of a lazy page when it is opened. The page of an app build linked the sheets of all pages, every used sheet was loaded a second time, and `import()` did not wait for it. Now the HTML links what the page needs at the start, and `import()` of a page ends when its sheets are there, too. A sheet that cannot be loaded does not stop the page.
  - A shared sheet goes in front of the sheets that follow it in the order of the imports, so it can stand in front of the sheet of a page that was opened before.
  - Rules of a lazy page no longer apply before the page is opened. An app that relied on them at the start has to import them there.
  - The sheets are also found when `cssNames` puts them into another folder than `entryNames` puts the scripts.

- 769b82f: Keep the page open when `zntc dev --lazy` first loads a route with its own stylesheet. The browser now keeps the application state while the server starts watching the route for edits.
- dbbf34e: Fix crashes when legacy decorators lower anonymous default classes without an existing generated name, preserving exact export and inner class identities.
- 5682724: Source maps and error messages name the right line after a Flow comment block (`/*:: … */`) and after a comment over several lines between the attributes of a JSX tag. An unclosed Flow comment block is now an error.
- 7365331: A source file that is a symbolic link belongs to where it really is, as in Node: `src/link.js`, a link to `../real/real.js`, finds `./near.js` in `real`, not in `src`, and several links to one file are one module. With `preserveSymlinks` it stays where the link is.

  An app with PostCSS, Sass or CSS Modules finds packages in the `node_modules` of a subfolder. The build used to stop with `ZNTC0100`.

- b526820: Linking large apps takes less than half of the time.
- de04488: `package.json` 의 `sideEffects` 에 적힌 파일에서도 아무도 읽지 않는 함수와 변수를 뺍니다. 전에는 그 파일의 모든 문장이 번들에 남았습니다. 실행할 때 효과가 있는 문장은 그대로 실행됩니다.
- 9735c3d: 압축하지 않은 번들에서 여러 줄 템플릿 리터럴의 값이 바뀌지 않습니다. CommonJS 모듈과, 동적으로 불러오거나 React Native·개발 서버용으로 감싼 모듈은 코드를 들여쓰면서 템플릿 안의 둘째 줄부터 탭을 하나씩 더했습니다. 여러 줄 주석도 원본대로 남습니다.
- 7a53966: Do not take a call for an import when the file has a `require` of its own. Files made by Browserify contain `function (require, module, exports) { require('./x') }`. The build failed because it could not find `./x`, or the bundle contained another file with that name.
- 312d04d: `logLevel` and `logLimit` only decide what is printed. The results of `build()` and `buildSync()` always hold all errors and warnings. With `logLevel: 'silent'` both lists used to be empty, so a script that wanted a quiet build took a broken one for a good one.
- 6ae6152: 루프 본문을 생성할 때 lexical Scope와 기존 참조를 연결하고 원본 본문 블록의 Scope 소유 관계를 보존합니다.
- 1f4d079: Lower a loop that follows another loop with the same variable and stands inside of a third one, when functions use variables of the loops, for ES5 and React Native. The compiler stopped with "invalid transform semantic edit: InvalidSymbol".
- da6d1b3: Lower loops, blocks, `switch` and `try` that follow a top-level `await`. When a function in them used one of their variables, or a pattern declared one, the compiler stopped, for example with "invalid transform semantic edit: InvalidSymbol" or "TLA body reference scope handoff failed".
- 56bec36: For ES5 and React Native, a `for (let …)` loop with a function in its body no longer stops the compiler if it is in a function inside of an `async` or generator function.
- d3ce855: generator 는 있고 `let` 이 없는 엔진(예: Safari 10)으로 빌드할 때, 클로저가 변수를 붙잡는 `while` · `do` · `for-in` · `for-of` 반복문 안에 `yield` 가 있으면 번들이 문법 오류가 되던 문제를 고칩니다.
- 6254dde: Leave the unused exports of a module out when `ns.f(...args)` is lowered for ES5, or `ns.f?.()` for ES2019 and below. `import { z } from 'zod'` had the texts of all languages and was four times as large for ES5 as for ES2015.
- 506fa56: Keep the inner constructor name of ES5-lowered classes when the outer class binding is renamed in a bundle (e.g. `--global-identifier`), regardless of whether the module uses a define.
- db2b966: `const` 를 `var` 로 낮춘 번들에서도 `const` 에 대입하면 항상 `TypeError` 가 납니다. 전에는 minify 하지 않은 번들에서 값이 바뀌었고, `for (const x of list) x = 1` 은 minify 해도 바뀌었습니다. React Native 번들에서는 `[x] = [1]` 처럼 구조 분해로 대입할 때도 그랬습니다.
- 315089f: Declare a namespace that lowered code reads as a value. `import * as lib from './lib.js'; lib.f(await x)` in a bundle for ES5, and `lib?.f()` for ES2019 and below, stopped with "lib is not defined". `lib?.f` is written as `lib.f` now, since a namespace is always there.
- 0e6a1a9: Report code that zntc cannot lower for the target as an error of the build with the name of the file (and the position, where it is known). It ended the whole process before ("zntc: fatal: invalid transform semantic edit"), with it a dev server or a script that uses `build()`.
- 564b87d: Apps with many lazy pages are built many times faster. The time no longer grows with the square of the number of chunks.
- d218af0: Apps with many lazy pages that use `import * as` are built many times faster.
- 37df2cf: A file with many thousands of writes to one variable no longer takes seconds to bundle.
- f990f3e: Fix "w is not a function" without `minify` when a parameter has the name of the variable behind a member of a namespace that another file exports: `import { z } from './named.js'; const read = (w) => z.named()`.
- f41d529: Include per-input `bytesInOutput`, imports, exports and entry points in bundle metafiles and `--analyze`. JavaScript and CSS outputs now report each input's contribution after final text edits, including shared stylesheets used by several chunks.
- f7947f3: Write the paths in a metafile relative to the working directory, like esbuild does. Inputs were absolute paths, outputs started at the output folder, and a single output was always called `bundle.js`. A tool that looks up entries of `inputs` by absolute path has to use `src/index.ts` instead of `/home/me/app/src/index.ts`, and `outputs` has `dist/index.js` instead of `index.js`.
- 409222e: `require()` 나 `import()` 로 불러온 ES 모듈에서 객체 메서드의 `var` 가 모듈의 변수로 바뀌던 문제를 고쳤습니다. 메서드끼리 값을 덮어쓰거나 `Identifier has already been declared` 로 실행되지 않았습니다(`d3`).
- f4a1c9d: Run minified development bundles. With `devMode` and `minify` together (`--dev --minify`), an app with a CommonJS package such as React stopped with "Cannot read properties of undefined (reading 'fn')", every update failed and loaded the page again, and a local variable could get the name of the file it reads from.
- 73d5eab: `--minify-whitespace`(`--minify` 포함)로 만든 번들에서 가져온 값을 담는 줄(`var x = require_y().z;`)에
  남아 있던 공백과 줄바꿈을 없앴습니다.
- 54b4684: Fix an abort in builds with safety checks when a minified parameter reuses the name of an imported namespace whose members are read directly.
- abc94de: `--minify` 가 조건을 접어 없앤 쪽에서도 쓰이던 상수의 선언을 지워, 남은 코드가 없는 이름을 읽던 문제를
  고쳤습니다. MobX 와 Redux Toolkit 의 오류 처리 코드에서 나타났습니다.
- 970f12f: A mistake in a source file, like a name that is declared twice, is always reported with its place. Some builds, most of all in development, went on with such a file and ended with an internal error like `InvalidCrossChunkExport`.
- 8e70440: Initialize forwarded named imports alongside eager default and namespace imports using exact provider and value-owner initializer handles, preserving original alias and source binding identities.
- b4ca80c: The `module` field of a package always comes before `main`. When `main` was a small file that only chooses between a development and a production file, ZNTC took it instead, which brought in all of the package: `import { getIn } from 'formik'` is 30 kB now, minified, not 62.
- d56cb9c: Reading the modules of an app needs fewer system calls, so more threads can work at the same time.
- a572917: Threads that write the output no longer copy a module while another one changes it.
- f998ffc: Builds need much less memory. A module keeps only what was made from its file, and not the memory that reading it took.
- cd51dac: Fix a crash with `minify`, for example with `@angular/core`: a file with `(() => location)()` and an imported constant read memory that was already freed.
- f26b776: Keep the names of the functions in an object literal with a computed key at the top of a module when minifying for ES5, as in `{ [key]: 1, load() {} }`. A name such as `load` was shortened, and two function expressions with one name got different names in readable output.
- 49df831: Fix wrong values in minified bundles: a short name inside a function could be the one of a variable that the function reads as `core.name` or through an exported namespace. It happened when the namespace is also used as a value and has its names from `export *`, or with `export * as inner`; zod stopped with "init is not a function".
- 232d707: Pass on names that are only known when the program runs through any number of files. With `export * from "./a"` and `export * from "pkg"` or `export * from "./old.cjs"` in that file, `import * as all` had these names as undefined, in development and for React Native also those of a namespace that is used as a value.
- b3718c6: Files with deeply nested functions are analyzed faster.
- 8af27b3: Give classes with computed field keys the name of the variable or property they are assigned to for es2015 to es2021: `view = class { [key] = 1 }` had an empty `name`.
- 0fa76f3: Give CommonJS files the `require` that they ask for. `typeof require` in such a file is now `"function"` in every output format, as in webpack and Rspack. A browser has no `require`, so UMD files took the wrong path there: `import 'moment/locale/ko'` stopped with "Cannot read properties of undefined". `typeof module`, `typeof exports` and `typeof define` are known, too, so minified output no longer contains the unused half of a UMD header, and a page with an AMD loader no longer takes the packages out of the bundle. A `require` that is used as a value, or called with a computed path, throws `MODULE_NOT_FOUND` where there is none, and works in ES modules for Node.
- 9cec8ca: Build applications with many chunks faster. For each chunk, the bundler looked at all files of the application again to choose short names, and worked out again what each namespace import stands for. It does that once now. An application with 25,000 files in 81 chunks needs about 30% less time for bundling and minifying, one with 19,000 files in one chunk 7 to 15% less. Small projects take the same time.
- 86da64d: Keep the names of methods and fields when bundles are minified. A method, getter or field called `module` or `exports` in a CommonJS file got the short name of the wrapper's parameter, so nobody could call it. One called `undefined` became `void 0() {}`, and the bundle was a syntax error.
- 7ac2c89: Leave out what only unused functions read of a namespace. `z.iso.date()` of zod 4.6.7 has 56 KB instead of 65 minified, `z.object()` 81 instead of 85: a function that nobody calls reads `core.regexes[format]`, which kept all regular expressions, and the unused methods of `z.object()` kept their helpers.
- d18a269: Fix "w is not a function" when a parameter or a local variable has the name of the variable behind a member of a namespace: `const read = (w) => space.named()` with `const w = ...; export { w as named }` in the other file.
- 61de9f0: `--target=es5` 에서 이름 없는 함수의 `.name` 을 지킬 때 헬퍼(`__name`, 1.8KB) 대신 객체 속성을 씁니다.
  헬퍼가 필요한 곳(이름 없는 class 등)에는 짧아진 헬퍼를 넣습니다.
- d903d59: linked namespace 출력에서 source declaration 심볼이 누락되면 원래 이름으로 조용히 복구하지 않고 오류를 내도록 했습니다 (#4819).
- 7658491: linked namespace 출력에서 source declaration이 다른 이름의 심볼을 가리키면 잘못된 rename을 적용하지 않고 오류를 냅니다 (#4819).
- 6cee4e5: A TypeScript file that has no import and no export of its own, only `namespace` with exports inside, no longer adds module helpers to a React Native bundle.
- 363b99c: Read the members of an exported namespace correctly in split CommonJS and IIFE output when `require()` reads the file of the namespace, too: `import { space } from "./barrel.js"; space.up()` ended with `up is not defined`.
- 9e703f0: Keep an exported namespace in preserved ES modules when the file that names it is not part of the output. An entry with `export { ns } from "./names.js"` exported nothing if `names.js` only passes names on.
- 2b460fd: namespace IIFE prefix에 잘못된 심볼 ID가 전달되면 이름 fallback으로 복구하지 않고 오류를 내도록 했습니다 (#4819).
- fbe7a06: Keep only what is read of a namespace inside of another one, such as `z.iso.date()` and `z.coerce.number()` of zod: 49 KB instead of 255 minified. A file that is needed as a whole keeps only the members that it reads of the namespaces it imports: `import { DateTime } from 'effect'` with the whole namespace as a value has 57 KB instead of 178.
- 48cd81c: Export `export * as name from './file'` with `--preserve-modules` when nobody in the build reads `name`. The files that import the namespace of such a file stopped with "does not provide an export named 'name'".
- ee4dfd6: `import()` works in the development server of the native CLI and of `startDevServer()`. The browser asked for a file that did not exist.
- 3d0d55d: Keep lowered field arrow captures in their actual constructor with exact binding and reference identities.
- 29190fc: ESNext 번들에서 초기값이 순수한 native using/await using 선언을 삭제해 자원 검증 예외나 dispose 호출을 잃던 문제를 수정합니다.
- a7ca561: Retain safe static-field member calls through nested bound call-result receivers without semantic reanalysis.
- fb8c57c: Build classes with a nested class in a computed field key for ES5 and React Native. The build could stop with "Generic prepass output failed exact semantic identity validation".
- 56e5f86: Give a namespace that is a member of another namespace its value. `import * as outer from "./b.js"`, where `b.js` exports `import * as ns from "./a.js"`, had a member that read an undeclared variable. Members from `export * as ns` were copies, so `outer.ns === ns` was false.
- 00db2e2: Retain nested optional member calls in static field initializer call trees while keeping computed field names on reanalysis (#4819).
- c920f26: Send only what has changed when a file is added during development. On React Native a new file sent dozens of files of React Native again that nobody had touched.
- f183afa: `new.target` 이 틀리던 문제를 고칩니다. 클래스 필드 안의 화살표 함수에 쓰면 낮은 타깃 빌드가 멈췄고, 필드 안에서 만든 다른 클래스나 함수에서는 `undefined` 가 되었습니다. React Native 0.84 이상으로 빌드하면 이름 있는 async 함수 안에서, 그리고 부모가 있는 클래스의 생성자가 `super()` 를 부르기 전에 쓰면 오류가 났습니다.
- d8028a9: Write no object for a namespace without `minify` when a parameter has the name of one of its members: `(issue) => util.issue(issue)` calls the function directly, and unused members of `util` are left out.
- ca253ad: Obey `--no-splitting` and `splitting: false` in the config for `zntc build`. The npm CLI ignored both without a word.
- cc30b95: The npm command line applies `--out-extension:.js=.mjs`, and `outExtension` of the configuration file. It accepted them and wrote `.js` files.
- 2888e0b: 객체 리터럴 메서드 안 `super` 가 그 객체의 프로토타입이 아니라 `Object.prototype` 을 보던 문제를 고쳤습니다 (#4729).

  ```js
  const o = {
    __proto__: {
      m() {
        return 1;
      },
    },
    n() {
      return super.m();
    },
  };
  o.n();
  // 네이티브: 1   /  이전(es5·Hermes): TypeError
  ```

  - **es5·Hermes**: 메서드가 함수로 바뀌면서 `super` 기준을 잃었습니다. 클래스 메서드 안의 객체 리터럴이면 바깥 클래스의 부모를 보았습니다(조용히 틀린 값).
  - **es2015·es2016 등**: async/generator 객체 메서드의 본문이 generator 함수로 옮겨지면서 native `super` 가 남아 `SyntaxError` 가 났습니다.
  - getter·대입·옵셔널 체인의 `super` 가 minify 없이 번들할 때 `__superGet`/`__superSet` 정의 없이 호출만 남던 문제도 함께 고쳤습니다.

  객체를 평가할 때마다 새 바인딩(`((_obj) => _obj = {…})()`, es5 는 `function`)에 담고 `Object.getPrototypeOf(_obj)` 를 기준으로 삼습니다. 그래서 루프 안에서 만든 객체들도 각자 자기 프로토타입을 봅니다. 또한 es5 에서 `_loop` 으로 추출된 루프 본문의 임시 변수를 `_loop` 안에 선언하도록 바꿨습니다.

- 216b96a: Require a bundler identity pre-pass for object-spread lowering so generated `Object.assign` references cannot be captured by source bindings (#4819).
- 7a7d4bb: 객체 리터럴 메서드 `super` 낮추기(#4729)가 만드는 `_obj` 파라미터가 같은 이름의 사용자 변수를 가리던 문제를 고쳤습니다.

  ```js
  const _obj = 5;
  const o = {
    __proto__: p,
    a: _obj,
    async n() {
      return super.m();
    },
  };
  // 이전(es5·es2016): o.a === undefined   /  이제: 5
  ```

  기존 이름 충돌 검사는 `_a`·`_b2` 같은 임시 변수 패턴만 봐서 `_obj` 를 걸러내지 못했습니다. 이제 소스에 식별자로 나오는 이름은 피합니다(`_obj2`, …).

- 1011d99: Accept `({ ...options, onChange: (value = 1) => value })`: an object in parentheses that begins with a spread and has an arrow function with a default value. It was refused as a syntax error.
- 2ff629e: `--minify` 에서 CommonJS 모듈의 같은 멤버를 여러 파일이 한 글자 이름으로 가져올 때, 함수 안의 같은 글자 변수에
  가려지던 문제를 고쳤습니다(예: `@headlessui/react` 의 `Fragment`).
- ce04194: `--minify` 와 `--splitting` 을 함께 쓸 때 한 청크 안에서 짧은 이름이 두 번 선언되던 문제를 고쳤습니다.
  `export * from` 으로 다시 내보내는 파일은 통째로 출력되는데, 그 안의 안 쓰이는 선언은 원래 이름으로
  남고 같은 이름이 다른 선언에도 주어져 "Identifier 'ka' has already been declared" 로 멈췄습니다.
- f1e9df4: Use one object for a namespace with `--splitting` and `--preserve-modules`. `z.iso.date()` with `export * as iso` inside of `export * as z` called another function or threw, a namespace was not equal to itself in two chunks, and its object was repeated in every chunk that uses it.
- 01015c3: Large files are bundled a little faster.
- c45cf8a: Require the bundler identity pre-pass when optional chaining, nullish coalescing, or logical assignment is lowered (#4819).
- 625a68f: Preserve short-circuit behavior and exact symbol identity for optional method calls after deep optional member receivers.
- dbecd04: Require the bundler identity pre-pass when optional catch bindings synthesize a catch parameter (#4819).
- 2e6b810: Retain optional member calls in computed static field names while preserving key evaluation order (#4819).
- 0a514ea: Retain optional member calls in static field initializers while preserving receiver identity and evaluation order (#4819).
- cb314e4: Keep the `?.` of `super.method?.()` in React Native output. It called the method in any case and threw a TypeError when the parent class does not have it.
- 5434a3f: `zntc build` obeys every option of `zntc bundle`, on the command line and in `zntc.config`. It used to ignore about ninety of them without a word, among them `target`, `browserslist`, `external`, `loader`, `drop` and `conditions`. What a page decides itself (`format`, `platform`, `outfile`, `entryPoints` and a few more) is an error that says why when it is a flag, and a warning when it stands in the config, so that `zntc bundle` and `zntc build` can share one file. A flag that has no effect on the command, such as `zntc build --port`, is an error, too. `zntc build` also prints the warnings of the bundler.

  Options of the config that no command read now work: `logLevel`, `jsxDev`, `tsconfigPath`, `aliasExact`, `dropConsole`, `dropDebugger` and `manualChunks`. `outbase` had no effect in any command and now is where `[dir]` in names begins. `manualChunks` works in `buildSync()`, `disableHierarchicalLookup` works in the JavaScript API, and `--line-limit` and `--sourcemap-debug-ids` work with `--splitting`.

  `zntc dev` always serves source maps. With `--sourcemap` it used to answer 404 for the map of the bundle. It no longer asks apps without React to install `react-refresh`.

  The native command line builds and serves pages with the same options. It reads `entryPoints`, `outfile`, `outdir`, `define`, `alias`, `loader` and everything else that has a flag from `zntc.config.json`, and names what it does not read. `define`, `alias` or `loader` as an object used to make it ignore the whole file. `--outdir` works for a single file.

  `zntc a.js b.js` without `--bundle` is an error. It used to convert the first file and say nothing about the others.

- c5bd33b: Report output files with the same name as the build error ZNTC0207. It names the output, the source files and a way out, such as the folder to pass with `--preserve-modules-root`. The build ended with `error: OutputPathCollision`, and `build()` without an output folder returned two files with one name.
- bf0b08f: 변환 결과의 독립 저장소가 producer에서 선택한 SymbolId를 유지하도록 검사합니다. 출력 후처리가 중복 ID를 새 ID로 나누거나 같은 이름의 var ID로 합치는 동작을 제거하고, 정상적인 var 재선언과 Annex B 함수 별칭은 보존합니다.
- 62328bd: Only add a file-level `"use strict"` to `--format=cjs` bundles when every bundled module is strict, so sloppy CommonJS dependencies (e.g. using `with`) keep working, and warn (ZNTC0800) when a `with` statement ends up in ESM output.
- 8c470b8: Keep a single file for older targets working when it has a variable of its own with the name of a global. `const Array = 2; [...list, ...more]` for ES5 stopped with "Array.isArray is not a function", because the helper at the top of the file read that variable. It is written as `Array$1` now, and an export keeps its name.
- d364ceb: Find a package whose `main`, `module` or `browser` names a folder, such as chalk 4 (`"main": "source"`). It means the index file in that folder. The build said "Cannot resolve module".
- f112ca4: The dev and preview servers do not serve `.npmrc`, `.yarnrc.yml` and `.envrc` either, which can hold access tokens.
- 7c90d60: With `--platform=node`, `events/`, `buffer/index.js` and other paths of npm packages that are named like a module of Node are bundled. They were left in the output as imports, which failed where the packages are not installed. For a browser, such a path is an error when the package is not installed, and no longer an empty module. `events`, `node:events`, `fs/promises` and the other modules of Node are treated as before.
- 5d41243: re-export가 있는 프로젝트의 빌드가 드물게 비정상 종료될 수 있던 문제를 고쳤습니다.

  모듈을 여러 스레드가 동시에 출력하는 동안 export를 찾은 결과를 잠금 없이 공용 표에 저장했습니다. 이제 출력하는 동안에는 표를 읽기만 합니다.

- cdbdc57: Fix ES5 lowering of functions with parameter expressions and a same-named body `var`: the body variable now starts with the parameter's value (it was `undefined`), and `function f(x = 3) { var x; }` no longer crashes with `DuplicateBinding`.
- 5bcd4a3: Pass on a default export with `--preserve-modules --format=cjs` and `--target=es5` again: `export { default as x } from "./a.js"` was `undefined`, and with `--minify` the file stopped with a ReferenceError.
- a2df170: Pass on the names of an ES module that a CommonJS file requires when both are in different output files. With `--splitting --format=cjs` the file with `export * from "./a.js"` read variables that it does not have, and with `--preserve-modules --format=cjs` it kept the first value of a `let`.
- c68d785: Leave the object of a namespace out when a program only reads members of it that are known: `import { z } from 'zod'` and `import z from 'zod'` give the same output as `import * as z from 'zod'`. With the default import all of zod was in the bundle, 281 KB instead of 58 minified.
- 7e62e0c: `import()` 를 한 파일로 묶을 때, 함수와 상수만 선언하는 모듈은 감싸지 않습니다. 그런 모듈은 불러오기 전에 실행할 것이 없으므로 번들의 최상위에 놓고, 그 모듈이 import 하는 모듈은 그 모듈을 import 하는 쪽이 같은 순서로 시작합니다. `lodash-es`·`date-fns`·`d3` 처럼 작은 모듈이 많은 라이브러리의 번들이 작아집니다. strict 가 아닌 CommonJS 파일이 섞인 `iife`·`umd`·`amd`·`cjs` 출력은 그대로 감쌉니다.
- 3cc7de1: Keep preserve-modules import values and namespace receivers when the native caller disables the entry guard, using exact source-scope initializer calls without a guard provider.
- b819a18: 클래스 상속처럼 낮춘 코드가 쓰는 런타임 헬퍼를 모듈로 감싸지 않습니다. 헬퍼는 함수 정의뿐인데도, 쓰는 모듈마다 헬퍼를 시작하는 호출이 붙었습니다. React Native 번들이 작아지고 앱이 더 빨리 시작합니다.
- 1e224c1: Write static class fields with a plain value without a function around it. `static size = 1` became `Foo.size = (function() { "use strict"; return 1; })()` for targets below ES2022 and with `useDefineForClassFields: false`; it is `Foo.size = 1` now. An unused object whose computed keys are read from another object also leaves bundles for ES5.
- b0b9402: 플러그인이 돌려준 내용을 항상 파일 대신 씁니다.
  - `onLoad` 의 `contents: ''` 와 `onTransform`·Vite 플러그인의 빈 `code` 는 무시되고 디스크의 파일이 번들에 들어갔습니다. 이제 빈 모듈이 됩니다.
  - `loader: 'json'` 이면 돌려준 내용과 관계없이 디스크의 파일을 읽었습니다.
  - `loader: 'file'`·`'copy'` 로 돌려준 내용은 JavaScript 로 해석되어 깨졌습니다. 이제 그 내용이 출력 파일이 됩니다.

- a9802a2: Preserve outer references in downlevel parameter initializers and keep same-named body declarations distinct, including function names, strict directives, and source-map positions.
- 94bbcca: minify 없이 번들할 때 async/generator **메서드**와 `async function*` 의 런타임 헬퍼 정의가 빠져 실행 즉시 `ReferenceError` 가 나던 문제를 고쳤습니다 (#4727).

  ```js
  const o = {
    async m() {
      return 1;
    },
  }; // es5~es2016: __async is not defined
  async function* ag() {
    yield 1;
  } // es2017·node8·chrome60·safari11: __asyncGenerator is not defined
  ```

  번들러는 변환이 필요한 모듈만 미리 골라 헬퍼를 번들에 등록하는데, 이 판정이 객체 메서드를 보지 않았고 async generator 를 async·generator 따로만 봤습니다. `--minify` 는 판정과 무관하게 항상 변환해서 가려져 있었습니다.

- c39a18a: Publish preserved wrapped ESM exports as live CommonJS named getters and create semantic guarded source import callers for that output path.
- 22de2a2: Read values between files that import each other correctly in the output of `--preserve-modules --format=cjs`. A value that the other file sets after the first import stayed `undefined`, and Node warned about `exports_x` inside a circular dependency.
- b8ad921: `--preserve-modules --format=cjs` 출력에서 쓰이지 않아 빠진 파일의 이름을 읽으면 ReferenceError 가 나던 문제를
  고쳤습니다. 이제 그 이름은 `undefined` 입니다.
- 84d2b52: `--preserve-modules --format=cjs` 에서 `require()` 로 부르는 ES 모듈이 기본값·나머지·구조 분해 매개변수를 가진
  함수를 export 하면 "InvalidCrossChunkExport" 로 빌드가 멈추던 문제를 고쳤습니다. `d3`, `@apollo/client` 등이 해당합니다.
- d473549: Give `import()` the default export in the output of `--preserve-modules --format=cjs`. `m.default` was an object with all exports, and the values were copies from the moment of loading. The output calls `require()` now: `Promise.resolve().then(() => require("./lazy.js"))`.
- 6fa7c6c: Run a CommonJS file at the place of its `import` in the output of `--preserve-modules`. In `import "./e.js"; import f from "./f.cjs"; import "./a.js"` it ran after `a.js`. This holds for files that only ES modules import; a file that is also read with `require()` runs when the first reader asks for it, as before.
- fcd9ac0: Create semantic source callsites for synchronous preserve-modules ESM default, namespace, bare and mixed import evaluation, preserving namespace receivers and live re-exported defaults without changing source default-expression snapshots.
- 990e8b5: Give the names of `export * from "./a.js"` their values in `--preserve-modules --format=cjs` output. All of them were `undefined`, also in the entry of a library.
- 234f006: Load packages and files in the order of their imports with `--preserve-modules`. ES module output loaded all external packages first and CommonJS output all of them last, so `import './polyfill.js'; import 'package'` ran in the wrong order in one of them.
- 5d74784: HMR의 rename 스냅샷을 동일한 semantic 소유권에서만 정확한 SymbolId로 재사용합니다. 재파싱된 모듈은 이름으로 이전 심볼을 추측하지 않고 rename 계산을 다시 실행합니다.
- 71bce2d: Preserve public default and named exports in wrapped preserve-modules ESM output, connect supported guarded import callers through their exact semantic bindings, and keep virtual helper imports aligned with emitted paths.
- 485709e: Build class expressions with private members and a field such as `a?.b` or `a ?? b` for es2015 to es2019. The build crashed.
- e8536c9: ES5 and React Native: build a private generator method that uses the name of its class, as in `class A { *#each() { yield A; } }`. The build stopped with "InvalidScope".
- e2e2f37: Build async methods whose `switch` reads a private member (`async #n() { switch (this.#t) {} }`) or whose objects and classes have a private member as key for the targets es2015 and es2016 again: the build stopped with "private reference", for example for `@prisma/client`.
- b3b1253: Install the private methods and accessors of a class before its first field in output for targets up to es2021, wherever they stand in the class. `class A { x = this.#m(); #m() {} }` threw "attempted to get private field on non-instance", for example in `marked`.
- 0aca80d: Lower private names in the computed keys of a class inside of a class, as in `class { static [this.#key] = 1 }`. The compiler stopped with "private reference … actual … expected …".
- c6924f8: Lower private references in closures saved by computed class keys, including the decorator output in `puppeteer-core`. Keep key evaluation after the superclass and before static initialization. Classes created in a loop now keep their own computed field names when a key captures a private member.
- 114e5ff: Keep producer-selected reference identities when output names are supplied by symbol ID instead of rebinding from intermediate AST spelling.
- 94bf06f: A build no longer checks its own bookkeeping again in every step.
- 5b39cdb: `--target=es2015` ~ `es2021` 에서 public class field 가 다운레벨되지 않던 문제를 고쳤습니다 (#4629).

  public class field(`class C { n = 7 }`)는 **ES2022** 문법인데, 필드 낮추기가 **`class` 비트(ES2015)에 종속**돼 있었습니다. class 전체를 함수로 낮추는 es5 에서만 필드가 생성자로 들어갔고, class 는 네이티브지만 필드는 아닌 **7개 타겟(es2015~es2021)** 에서는 필드가 그대로 남아 타겟 엔진이 **파싱조차 못 했습니다**. 이제 `class_field`(ES2022) 비트로 독립 게이트합니다.

  **의미론**: `useDefineForClassFields` 가 기본값(`true`)이면 필드는 대입이 아니라 **own property 정의**입니다. 그래서 `__publicField` 헬퍼로 낮춥니다 — 상위 클래스에 같은 이름의 setter 가 있어도 그 setter 를 타지 않고, 초기값 없는 `u;` 도 `'u' in obj === true` 입니다. `useDefineForClassFields: false` 로 두면 기존 대입 의미론(`this.n = 7`)을 그대로 유지합니다.

  ⚠️ **동작 변화**: `--target=es5` 의 인스턴스 필드도 이제 정의 의미론을 따릅니다. 예전에는 `this.n = 7` 대입이라 상위 setter 를 타고 초기값 없는 필드가 사라졌습니다 (static 필드는 예전부터 `Object.defineProperty` 를 썼으므로, 이제 둘이 대칭입니다).

  static field 와 static block 의 **소스 순서**도 함께 고쳤습니다 — `static a = …; static { … } static b = …` 에서 block 이 필드 뒤로 밀리던 문제입니다.

- e5f5b24: Keep escaped public export keys distinct from private initializer and namespace transports by reserving and comparing their JavaScript StringValue exactly once.
- 6a2d9b3: minify 산출물에서 `__publicField` / `__asyncDelegator` 가 축약명을 쓰도록 고쳤습니다.

  `__publicField` 는 **class field 하나마다 한 번씩** 호출되는데 축약 테이블에 빠져 있어, 필드 수 × 13자가 그대로 실렸습니다. 클래스 200개 규모의 앱을 `--target=es2017 --minify` 로 빌드하면 **8,283 bytes(−15.6%)** 가 줄고, esbuild 대비 크기 비가 **1.26x → 1.06x** 가 됩니다.

  동작 변화는 없습니다(식별자 이름만 바뀜). 낮추지 않는 타겟(esnext/es2022)의 산출물도 그대로입니다.

- 476b141: Drop an unused call marked with `/* @__PURE__ */` also when it stands in parentheses, which is how TypeScript writes classes for ES5, and when it is the last of a chain, such as `styled.div.withConfig({})(css)`.
- e77f517: Retain unresolved optional roots in computed static field keys and read external accessors once (#4819).
- 6443f52: Keep parameter initializer closures separate from same-named body `var` bindings when downleveling non-simple parameters.
- 2f43976: Preserve source strictness in single-module CommonJS output files when preserveModules is enabled.
- 91e7782: Register ES5 destructuring parameter temporaries with their exact symbols when they are created.
- e786db2: Preserve captured parameter arrow helper imports and runtime intrinsics.
- 6f65465: Wrap React Native bundles in a function unless `format` is set. Their top-level variables were global: an `import ErrorUtils` inside React Native replaced the global of the same name, and apps stopped before the first screen. Code that read a variable of the bundle as a global has to assign it to `globalThis`, and a library whose exports another tool reads needs `format: 'esm'`. Bundles of any size work: Hermes accepts at most 65,536 variables in a function, and the variables above that number are declared in a function around it.
- 27e77cb: React Native 번들에서 아직 불러오는 중인 모듈의 `export` 를 읽으면 오류를 내지 않고 Metro 처럼 `undefined` 를 돌려줍니다.

  React Native 의 `fetch` 모듈이 자기 자신을 이렇게 읽기 때문에, 앱이 `ReferenceError: fetch is not defined - temporal dead zone` 으로 시작하지 못할 수 있었습니다. 다른 플랫폼에서는 전처럼 표준대로 오류를 냅니다.

- a35358a: The native command line sends an error that a React Native entry throws to `ErrorUtils.reportFatalError`, as the npm command line and Metro do. It ended the bundle without the error screen of the app before. `"entryErrorGuard": false` in `zntc.config.json` turns it off. With `--splitting`, chunks no longer call a guard function that they do not have ("\_\_zntc_guarded is not defined"), and an entry in `iife` format has the guard, too.
- bc790bb: For React Native, `continue` and `break` with the label of a `for…of` loop work if a function in the loop uses its variable. The bundle had a syntax error.
- 01c2560: Read a variable that its own file changes through a barrel in a React Native library (`--platform=react-native --preserve-modules`). `import { count } from "./index"` was undefined at its first use when `count` came from `export let count` of another file.
- 54388de: React Native 번들에서 빠지던 옵션과 소스맵 링크를 고쳤습니다. `--max-workers`(`--jobs`)와 `--sourcemap-debug-ids` 가 이제 적용됩니다. `--sourcemap-output` 을 쓰면 번들 끝에 링크가 두 개 생기고 그중 하나에 빌드한 컴퓨터의 전체 경로가 들어갔는데, 이제 소스맵 파일 이름만 하나 남습니다.
- 09d9252: The development servers find `react-refresh` wherever an import of it would: in all folders above the app, as in a workspace with packages at its root, and for an app that is reached through a link. They only looked next to the entry file and in the working directory. They warned "react-refresh not found" although it was installed, and components of a linked app, or of an app served with `zntc --serve`, lost their state on a save.
- 2c89c1d: A rebuild in `watch()` or the dev server no longer reads beyond the end of a list, which could crash it, when a file dropped out of the app.
- 08a45ee: `watch()`가 도는 동안 `require()`하던 ES 모듈을 `import`만 하게 고치면, 새로 빌드한 것과 결과가 달랐던 문제를 고쳤습니다.

  `require()`에 필요한 껍데기가 그 파일과 그 파일이 import하는 파일들에 계속 남았습니다. 그래서 결과가 더 컸고, 코드 분할에서는 `Duplicate export`로 실행되지 않거나 `preserveModules`에서 값이 빠지기도 했습니다. 이제 다시 쓰는 모듈도 파싱한 직후의 상태에서 새로 정합니다.

- 4c7fe12: Compile private methods that call themselves and use the name of their class (`class Tree { #walk() { this.#walk(); new Tree(); } }`). Targets below ES2022 and React Native refused the file with `TransformError` or ZNTC0300.
- 1738d62: `export { default as x } from "./x"` gives the right value for CommonJS modules and assets.
  - An ES module entry that re-exported several of them gave every name the value of the last one, and failed to parse with `--preserve-modules`. The same happened to equally named members of two CommonJS modules.
  - An asset such as `./file.txt` behind such a re-export was an undefined variable or the value of another module.

- b169117: `--preserve-modules` 에서 다른 파일을 거쳐 다시 내보낸 네임스페이스(`export * as ns`, `import * as ns; export { ns }`)를 통째로 읽거나 또 내보내면 없는 변수를 가리키던 문제를 고쳤습니다. `Export 'ns' is not defined in module` 이나 `ReferenceError` 로 멈췄습니다.
- c69e37a: With `--format=cjs`, `import "pkg"` and `export * from "pkg"` of an external package load it, and `export { name } from "pkg"` and `export * as all from "pkg"` of an entry can be read. The first two were dropped without a word, the others stopped with a ReferenceError. `export * from "./file.cjs"` of an entry runs the file and passes its names on.
- db44ea1: Treat `--base ./` like `--base .`: assets get relative addresses instead of `/./main.js`.
- d0dea83: `zntc dev` no longer reloads the page for files that did not change. On macOS, files written shortly before the server started could be reported late and cost the state of the page. Editors that save through a temporary or backup file, like JetBrains IDEs and Vim, reloaded the page with every save. Now a saved stylesheet or script is updated in place there, too. A save during the first build, or one that macOS does not report, no longer gets lost.
- b512eb1: `--minify-syntax` 로 상수식을 접은 CommonJS 파일이 `require()` 하는 다른 파일의 내용이 통째로 사라질 수 있던 문제를 고쳤습니다.

  `process.env.NODE_ENV === 'development' && …` 같은 식이 있는 파일에서, 상대 파일이 `Object.defineProperty(exports, …)` 로 내보낸 값이 `undefined` 가 되었습니다. Expo SDK 58 과 59 의 릴리스 번들에서 `NavigationContainer` 같은 모듈이 빠져 앱이 시작하지 못했습니다.

- 2de72a8: `require.context()` 를 쓰는 ES 모듈을 `require()` 로 불러오거나 React Native 용으로 번들하면, 개발용이 아닌 번들에서도 `__zntc_modules is not defined` 로 죽던 문제를 고쳤습니다. Expo Router 의 라우트 목록이 이 모양입니다.
- 7c2cf58: Run the main part of a CommonJS program that is bundled for Node. `if (require.main === module) start()` was never true in a bundle, so a command written like this did nothing. It is now true when Node starts the bundle, with `--format=cjs` and `--format=esm` (there it needs `import.meta.main`: Node 24.2, Bun or Deno), and false in the files that the program loads. With `--preserve-modules` it stays false.
- a336b56: Report `require()` of a module with top-level `await` as the build error ZNTC0107. The build succeeded, and the values were `undefined` or, in split CJS, IIFE, UMD and AMD output, the program ended without running.
- 9522ba2: Fix a rare crash while an app is bundled that imports names from a package with a large index file, such as `@apollo/client`.
- 3e34c80: Threads that resolve imports no longer wait for each other.
- 4902c2e: Fix syntax minification dropping live top-level declarations in some CommonJS packages (e.g. Vue's `DOMTransitionPropsValidators`, causing `ReferenceError`) when a module was re-analyzed after the pre-pass minifier ran.
- fe2e30e: ES5 bundling now keeps the exact semantic graph for audited `new.target` lowering, including lexical arrow captures. Modules with direct `eval` still use semantic reanalysis.
- 5177168: 숫자 상수 전파 후 semantic graph를 유지할 때 새로 접힌 export 초기값의 constant facts를 정확한 선언 SymbolId에 갱신합니다. re-export 체인의 후속 import도 최신 숫자로 인라인됩니다.
- c5c1159: React Native 번들에서 export 마다 두던 초기화 표시(`__initialized`)를 없앱니다. 아직 초기화되지 않은 export 는 React Native 에서 `undefined` 로 읽히는데, 낮춘 변수는 표시가 없어도 그렇습니다. 모듈 안에서 먼저 읽을 수 있어 따로 검사하는 변수에만 남습니다. `--preserve-modules` 로 만든 파일이 배럴을 거쳐 읽은 값이 `undefined` 이던 것도 고칩니다.
- bb9a9cc: React Native 번들에서 같은 모듈을 여러 번 `require()` 하거나 `import` 하면 매번 같은 객체를 받습니다. 전에는 호출할 때마다 export 를 전부 옮긴 새 객체를 만들었습니다. 순환 참조 중에 가져온 객체에도 나중에 추가된 export 가 보입니다.
- 914ed40: React Native 번들이 의존 모듈을 시작할 때마다 함수를 새로 만들지 않습니다. `__zntc_guarded(function(){return init_a();})` 가 `__zntc_guarded(init_a)` 가 됩니다.
- d3ce855: React Native 번들에서 화살표 함수와 generator 를 `function` 과 상태 기계로 바꾸지 않고 그대로 둡니다. 지원하는 모든 Hermes 버전이 두 문법을 명세대로 실행합니다. 번들이 작아지고, 화살표 함수에 `new` 를 쓰면 이제 명세대로 `TypeError` 가 납니다.
- 69b6a7c: `--rn-version` 이 0.84 보다 낮으면 class 와 async function 도 낮춥니다. React Native 문서는 모든 버전에서 둘을 쓸 수 있다고 하지만, 0.83 까지의 `hermesc` 는 컴파일하지 못해 `invalid statement encountered`·`async functions are unsupported` 로 릴리스 빌드가 실패했습니다. `<=0.84` 처럼 가장 낮은 버전에 맞추는 지정도 같습니다.
- 221a282: Run a module before a member of its namespace is read in React Native release bundles. `ns.x` was `undefined` when `ns` came from `export * as ns from "./a.js"` in another file.
- 213ad41: 런타임 helper 호출과 import binding이 생성부터 같은 semantic symbol identity를 사용하도록 했습니다 (#4819).
- 2327314: Avoid eager reads of the global `Symbol` constructor in the keep-names runtime helper.
- 90aea82: A build that reads files from the disk cache gives the same bundle as the build before. With `verbatimModuleSyntax`, a file that is only imported with `import { type A } from './a'` ran in the first build and was missing in the next one.

  In Flow files such an import no longer loads the other file, as with Babel and Metro. React Native bundles are a little smaller for it.

- 26debc4: With the disk cache, files with the same text but another kind, such as `a.js` and `b.mjs`, no longer get each other's meaning of `this` and strict mode.
- 17bf0da: Lower two loops with the same variable name inside of a third loop when functions use variables of the loops, for ES5 and React Native. The compiler stopped with "invalid transform semantic edit: DuplicateBinding".
- c267e7d: Watch mode no longer loses a file that is saved while a build runs. The watcher learns from the build which files to follow, and took a file saved in between for the one the build had read, so the output kept the old text until the next save. This concerned the first build most, in `watch()`, `--watch` and the native dev server.
- a371ef6: A file that imports itself, as in `import * as self from './self'`, runs in development, in React Native bundles and behind `require()`. It stopped with "\_\_toCommonJS(...) is not a function" or with a name that is not defined.
- 981ce5c: A file that calls `require()` for itself gets its own exports. The bundle stopped with "module.exports is not a function".
- d376390: `zntc --serve --bundle` of the native program follows the options of a build, such as `--define`, `--alias`, `--loader`, `--inject`, `--external` and `--run-before-main`, which it ignored.
- 85f186a: Build classes with fields and more than one `super()` call for older targets when a field has a function or a class as its value. The build stopped with an error or a crash.
- 3b51bc9: CommonJS 모듈의 같은 멤버(`react/jsx-runtime` 의 `jsx`, `react` 의 `useState` 등)를 여러 파일이 가져오면
  출력 파일마다 변수 하나만 만들고 함께 씁니다. 그 변수의 이름도 이제 줄입니다. 컴포넌트가 많은 앱에서 파일마다
  100바이트쯤 줄어듭니다.
- 5281885: Threads that resolve imports at the same time no longer write to the same memory without a lock.
- cd3978d: React Native 개발 서버가 웹 개발 서버와 같은 비공개 파일 목록을 씁니다. `.envrc`, `.npmrc`, `.yarnrc.yml` 도 자산으로 내주지 않습니다.
- f3db5bf: Shorten negated and nested conditions in minified function bodies, and remove redundant else branches after returns. Preserve the order and source locations of conditional effects.
- a345097: Keep the key of a short property in an assigned pattern when its variable gets another name, as in `if (o) { let x; ({ x } = o); await next(); use(x); }`. In an async or generator function, React Native builds read the property under the new name and got `undefined`.
- 056fc6b: Keep the folder of the build out of the output. The internal variables for namespaces were named after the absolute paths of the files, and `--target=es5` with `--splitting` or `--preserve-modules` wrote these paths as text. The same source gave a different output in each folder. The names are a short hash of project-relative paths now.
- 9118ef9: Build classes for es2015 to es2021 whose constructor uses a name as `{ v }` that a field reads, too. The build stopped with `TransformError`, for example for `@apollo/client`. A property `.v` in a field no longer changes the name in the constructor.
- 4b98bf6: Inline simple local functions and const arrows called once in minified ESM bundles. Keep argument evaluation order and source mappings, and preserve the receiver behavior of returned methods.
- a8af951: Write shorter UTF-8 text for printable Unicode escapes in minified JavaScript strings. Keep escaped line breaks, direction controls, lone surrogates and tagged template text intact.
- 2a818e2: Build classes whose base or computed key is shortened by `--minify`, as `class extends (0, Map) { [key] = 1 }`. The build was refused.
- 7ab8c5d: Write smaller classes for ES5 and React Native. The methods and accessors of a class are properties of one object, `__classMethods(C.prototype, { a: function () {}, get b() {} })`, instead of a call of `Object.defineProperty` for each. They also stand in the order of the source now: of `get a() {}` and `a() {}` in one class the later one counts, and `Reflect.ownKeys(C.prototype)` gives the same order as in Node.
- 4a81f73: Write shorter ES5. Template strings use `"".concat(value)` instead of a helper for every value, the properties behind a spread are copied with one call instead of one for each, and `const [a, b] = useState()` reads both values at once where nobody can see a difference. The texts of the helpers are half as long. In 151 packages the helpers shrink from 783 KB to 485 KB, and code for ES5 by 2.6 percent. Results and the order of calls stay as in the source; the getter of a half accessor behind a spread is no longer lost.
- 5159b09: Import only the names that a chunk reads with `--splitting`. A chunk with `import * as ns` of a module in another chunk listed all exports of that module, although it read one.
- d997db7: `import 'pkg'` 가 가리키는 파일에 부수 효과가 없어 번들에서 빠지면, 실행할 때 `ReferenceError: init_... is not defined` 로 죽던 문제를 고쳤습니다. 이제 그 파일이 불러오는 파일 가운데 부수 효과가 있는 것을 순서대로 실행합니다.

  `package.json` 의 `sideEffects` 에 일부 파일만 적은 패키지에서 생겼습니다. `expo-asset` 이 그런 패키지라, Expo 앱의 릴리스 번들이 시작하지 못했습니다.

- f8b9dfa: Read a path such as `"./compile.js"` in `sideEffects` of a `package.json` as that one file. Every file of the package with the same name was kept, for example `v4/core/compile.js` of zod. A name without a folder (`"*.css"`) still matches in all folders.
- f0c759f: `transpile(code, { format: "cjs" })` and `zntc file.ts --format=cjs` keep what the file means. A default export next to named exports no longer drops the names, exported values that change are seen by the importer, imports run before the code, `export *` leaves the default and own names alone, `export * as ns` and `export { x as "a-b" }` work, and imported names are read at every use. A file with `import` or `export` is marked with `__esModule`, and a default import of a package with that mark is its default. `import x from "pkg"` of other packages is `module.exports`. TypeScript's `"esModuleInterop": false` in `tsconfig.json` turns that off.

  A file whose only export is the default was `module.exports = value` before. It is `exports.default` now, as with esbuild, Babel and TypeScript, so `require("./file")` in hand-written CommonJS becomes `require("./file").default`. Bundles still write `module.exports = value`, and `outputExports` (`--output-exports=auto`) works for one file as it does for a bundle. It was ignored before.

- 1b86cce: A plugin hook that takes longer than 30 seconds, or that waits so long for other hooks, is no longer skipped without a word. The build waits for it and prints after 30 seconds which plugin and hook is still running.
- 2b6c301: generator/async 함수 안 구조분해의 rest(`const { a, ...rest } = o`, `const [x, ...rest] = arr`)가 es5·Hermes 에서 `undefined` 로 남던 문제를 고쳤습니다 (#4750).

  상태 기계는 구조분해 선언을 대입으로 낮추는데, 그 경로가 rest 를 처리하지 않았습니다. Hermes 는 #4712 이후 이 경로를 타면서 회귀했습니다.

- 7f472e2: Make classes in ES5 and React Native output smaller: a constructor no longer checks `this` where `super()` has certainly returned, and the fields of a class are defined with one call.
- 669236d: Builds of apps with very many files no longer spend much of their time on putting the list of the read files in order.
- f32c67c: 압축한 번들의 소스맵이 올바른 위치를 가리킵니다. 한 줄에 놓인 모듈들이 자기 파일 안의 열 번호를 그대로 써서, React Native 를 포함한 릴리스 빌드의 스택 추적이 엉뚱한 모듈과 줄을 가리켰습니다. 래퍼, 배너, 다시 쓴 `import()`, 청크 이름의 해시 뒤에 오는 열도 `--minify` 여부와 관계없이 맞습니다.
- a211d83: npm CLI 와 JS API 로 만든 단일 번들의 `//# sourceMappingURL` 에 맵의 파일명만 적습니다. `outfile` 의 경로가 그대로 들어가 맵을 찾지 못했고, 절대 경로를 주면 빌드한 컴퓨터의 디렉터리가 번들에 남았습니다. 맵의 `file` 도 파일명만 적습니다.
- fb76583: Fix code-splitting imports that could capture a same-named free global in the consuming chunk, and imports of same-named exports from entry chunks that failed with `does not provide an export named 'v$1'`.
- 40b0555: 여러 파일로 나누는 출력(`--splitting`, `--preserve-modules`)에서 `export * from` 으로 다시 내보내는
  파일도 쓰이는 문장만 출력합니다. 지금까지는 파일 전체를 출력하면서 안 쓰이는 문장의 import 는 지워서,
  Redux Toolkit 을 쓰는 앱이 "weakMapMemoize is not defined" 로 멈출 수 있었습니다.
- 813b5cf: 코드 분할에서 `import()` 로 여는 파일이 다른 청크의 이름을 다시 export 할 때, 이름이 같은 export 가 두 파일에
  있으면 한쪽 값이 다른 쪽 값으로 바뀌던 문제를 고쳤습니다. 빌드 오류 없이 잘못된 값이 나왔습니다.
- 854b177: Fix ES5 spread calls such as `fn(...args)` when the function has no `apply` method or defines its own, as in arktype. Method calls keep their receiver through parentheses and getters that reassign the variable.
- 7881a0c: Keep the final name of anonymous Stage 3 class wrappers tied to their exact `SymbolId`.
- 142e067: 표준 Stage 3 decorator 변환은 class 문법을 지원하는 번들 target에서 의미 그래프를 재분석하지 않고 유지합니다.
- c851e0e: Emit standalone array spread helpers with their selected SymbolId names.
- 9b91e38: Emit the standalone async runtime helper with its semantic symbol's collision-free local name.
- 3795ade: Emit the standalone async-values runtime helper with its semantic symbol's collision-free local name.
- 89ab7b9: Emit the standalone super-call helper with its collision-free SymbolId name.
- 7842588: Emit the standalone ES5 class call check helper with its collision-free SymbolId name.
- e36e70b: Emit standalone derived-constructor helpers with their selected SymbolId names.
- 7ed360c: Emit the standalone ES5 generator runtime helper with its semantic symbol's collision-free local name.
- af847b5: Emit the standalone keep-names helper with its collision-free SymbolId name.
- a2b664d: Emit standalone legacy-decorator helpers with their selected SymbolId names.
- 1dc2151: Emit the standalone metadata helper with its selected SymbolId name.
- acb9630: Emit the standalone private field set helper with its collision-free SymbolId name.
- a88eb97: Emit the standalone private method getter with its collision-free SymbolId name.
- 5c592dd: Emit the standalone private method initializer with its collision-free SymbolId name.
- df163bc: Emit the standalone `__publicField` helper with its collision-free SymbolId name.
- 624c9cb: Emit the standalone read runtime helper with its semantic symbol's collision-free local name.
- e62d386: Emit the standalone ES5 object rest runtime helper with its semantic symbol's collision-free local name.
- 91a771a: Emit standalone Stage 3 decorator helpers with their selected SymbolId names.
- 5cf8e2f: Emit standalone static private field helpers with their selected SymbolId names.
- 6426411: Emit the standalone super-get helper with its collision-free SymbolId name.
- 6c6824c: Emit the standalone super-set helper with its collision-free SymbolId name.
- 45083a5: Emit the standalone ES5 tagged template runtime helper with its semantic symbol's collision-free local name.
- a952bb5: Emit the standalone parameter TDZ helper with its collision-free SymbolId name.
- bf6ee49: Emit standalone resource-management helpers with their selected SymbolId names.
- 272c15a: Emit the standalone values runtime helper with its semantic symbol's collision-free local name.
- b1b4d2a: Emit the standalone wrap-regexp helper and its self references with the same SymbolId name.
- 1840756: Accept a statement in parentheses after `export default function () {}`, as in `export default function () {}` followed by `(function () { … })()`. It was reported as "Anonymous function declaration cannot be invoked". Empty parentheses that are not the parameters of an arrow function are an error now, as in `();`.
- 6964d49: Tree shaking of large CommonJS files is faster.
- 282e031: Tree shaking reads CommonJS packages on all threads.
- 795b434: Run the statements of a file that only call or assign when a name comes through it, also with `"sideEffects": false`. zod sets the texts of its errors in such a statement: without it `z.string().min(3)` said "Invalid input" instead of "Too small: expected string to have >=3 characters".
- a7e9d92: A class with a `var` in its static block, inside a loop whose variable is used by a function, no longer stops the build for ES5 and React Native. The whole process ended there, a dev server included.
- d95f6ba: 클래스 밖으로 옮긴 static 초기값이 외부 클래스 변수 재할당이나 매개변수 가림 뒤에도 원래 클래스와 읽기 전용 class-self 의미를 유지하도록 합니다. direct eval 또는 동적 스코프의 클래스 환경을 안전하게 내릴 수 없으면 ZNTC1505 오류를 반환합니다.
- b76f4f8: 클래스 밖으로 옮긴 static 초기값의 this 참조가 생성 시 정확한 출력 클래스 SymbolId를 유지하도록 합니다.
- 5cac8e1: Lower block-level function declarations of strict (ESM) modules to block-scoped `let` bindings when the bundle runs them in sloppy mode (iife/umd/amd output, `__esm` wrappers, dev HMR), so Annex B hoisting can no longer overwrite another module's binding. Targets without `let` (ES5) are unchanged.
- 4bbeff5: ES 모듈로 만든 스크립트(`iife` · `umd` · `amd`)와 CommonJS 파일도 strict 모드로 실행합니다. 전에는 `export function me() { return this }` 의 `me()` 가 `undefined` 대신 전역 객체를 돌려주고, 선언하지 않은 이름에 대입하면 오류 대신 전역 변수가 생겼습니다. strict 가 아닌 CommonJS 파일이 함께 있으면 그 파일은 그대로 두고 ES 모듈만 strict 함수 안에 넣습니다.
- 48453dd: `iife` 와 `cjs` 로 나눈 청크에서도 `require()` 로 불러오는 ES 모듈이 strict 로 실행됩니다. 전에는 strict 가 아닌 파일과 같은 청크에 있으면 `this` 가 전역 객체였습니다. React Native 번들에서는 함수마다 붙던 `"use strict"` 가 모듈마다 하나로 줄어 번들이 작아집니다.
- f4e9801: `import('./x.css')`로 부른 스타일이 코드 분할 빌드(`zntc build` 포함)의 결과에서 빠지던 문제를 고쳤습니다. 이제 그 파일과 그 안의 `@import`까지 스타일시트로 나오고, 스크립트가 불릴 때 함께 연결됩니다. 앱 밖의 `.scss`를 `import()`로 부를 때와, CSS 파일을 진입점으로 직접 지정했을 때도 같습니다.
- bbf5b42: Methods of an object that read `super` and stand in front of an `await` or `yield` of the same object work in ES5 output: `{ __proto__: base, m() { return super.m(); }, data: await load(), ...rest }`. They threw "Cannot convert undefined or null to object".
- 32132aa: Read `super` in a default value of an object method from the object, also inside of an async method or a static block of a class for ES2015 to ES2021. It read the parent of the class.
- cec98fc: `super` in methods of objects that are made in a loop with `await` or `yield` in the object reads the prototype of its own object in ES2015 to ES2018 output. All of them read the prototype of the last one: `for (const v of [0, 1]) list.push({ ...(await load()), __proto__: { v }, get g() { return super.v; } })` gave 1, 1.
- 88db2a4: React Native: `this`, `super` and `arguments` in the arrow functions of parameter defaults work, as in `constructor(options = () => super.options)` or `function log(count = () => arguments.length)`. The build stopped with an error, or `super()` in a default set the wrong `this`.
- 1188089: Lower function declarations inside `switch` cases of strict modules to block-scoped `let` bindings in sloppy bundle output, so they no longer overwrite another module's binding, and stay callable after a jump past their case.
- f009ac3: Let a function in a `case` use a `let`, `const` or class of the same `switch` in CommonJS, IIFE and UMD output of a module. It failed with "ReferenceError: x is not defined".
- 803f803: ES5 로 낮출 때 값이 많은(8개 이상) 태그드 템플릿에서 해제된 메모리를 읽던 문제를 고쳤습니다. 인자가 틀리거나 컴파일러가 멈출 수 있었습니다.
- 7d219f1: Keep leading source comments after standalone runtime helper preambles.
- 48a00c5: Accept template strings that stand behind a tagged one with an escape that has no meaning, such as `String.raw` with `\1` or `\u`. Every later template of the file was refused with "Invalid escape sequence in template literal".
- b01fbff: Leave `this` undefined in an async method that is called without its object, in output for targets without async functions. It was the global object when the file is not strict code, such as a CommonJS file with a class: `const { load } = new Store(); load()`.
- b14a6a4: transpile() of a large file is faster.
- a68b7e6: A `tsconfig.json` above the folder of the entry is found when the entry is a relative path, as in `zntc src/main.tsx`. The search ended at `src`, so settings like `jsx` and `paths` were missing. The same holds for a relative `filename` of `transpile()`.
- 16277e9: A UMD or AMD bundle with `import "node:path"` or another external name with characters that a variable cannot have gets a valid parameter name (`NodePath`). The output could not be parsed.
- d78b2c3: Builds for modern targets need less memory: code that does not change is no longer copied.
- 28f7c90: Drop `export default name` when nobody reads the default. The statement and everything that `name` needs stayed in the bundle, so a package with a default object of all its functions was included as a whole.
- b2a98ca: Bring only the members that a program reads into the bundle when a package exports a namespace next to its functions (`import * as z from "./external.js"; export { z, z as default }`, `export * as locales from "./locales.js"`), also when the namespace is reached through several files or is a member of another namespace. `import { map } from "zod"` had grown from 115 KB in 0.1.10 to 327 KB.
- ab1f794: Retain safe unresolved external optional member invocations in static-field initializers without widening the global optional-chain gate (#4819).
- 634f034: Retain safe unresolved optional receiver chains with optional member invocations in static-field initializers (#4819).
- 929bbb2: Retain unresolved direct optional calls in safe static-field initializers while preserving external roots and import-scan boundaries (#4819).
- 55e4f12: Retain unresolved optional member roots in static field initializers while preserving single evaluation (#4819).
- ac1c4ff: `unsupported` feature 비트마스크가 32비트를 넘어설 수 있게 폭을 넓혔습니다 (#4628 · #4629 선행).

  `UnsupportedFeatures` 는 `packed struct(u32)` 에 feature 31개가 들어차 **여유 비트가 1개**뿐이었습니다. `async function*`(#4628)과 public class field(#4629)를 다운레벨하려면 비트가 2개 필요하므로 먼저 폭을 넓힙니다. 기존 feature 의 비트 위치는 그대로라 **계산되는 값은 전부 동일**합니다 (ES 타겟 13종 · RN 0.60~0.90 · 엔진 매트릭스 표본을 main 과 대조해 52/52 바이트 일치 확인).

  사용자에게 보이는 변화는 두 가지입니다.
  - `zntc.config.json` / JS API / WASM 의 `unsupported` 값 상한이 `4294967295` → `9007199254740991`(JS 안전 정수). 예전에는 2³² 이상을 주면 `invalid options JSON` 으로 거부됐습니다.
  - `transpile-options.schema.json` 재생성분에 `externalAlias` 가 포함됩니다 — DTO 에는 이미 있었지만 스키마 재생성이 누락돼 빠져 있었습니다.

- ab70ea2: Drop an unused class that extends a class from another file, a variable or a global such as `EventTarget`. It stayed in the bundle with all that it needs: one name from `three` was 190 kB instead of 60. Errors of code that nobody uses are not preserved, for example when the extended name does not exist.
- 119190a: `require()` 나 `import()` 로 불러오는 ES 모듈과 React Native 의 모듈에서도 아무도 읽지 않는 함수와 변수, 그리고 그런 코드만 읽는 파일을 번들에서 뺍니다. 그래서 `if (__DEV__)` 안에서만 쓰는 파일이 릴리스 번들에 남지 않습니다.
- e7a183e: 아무도 읽지 않는 모듈의 exports 객체를 번들에서 뺍니다. 감싼 모듈은 export 마다 getter 가 달린 객체를 만드는데, 이름으로만 import 하는 모듈에는 필요 없습니다. 다른 모듈의 export 를 넘겨주기만 하는 getter 는 이제 그 모듈의 객체를 거치지 않고 변수를 바로 읽습니다. React Native 번들과 `import()` 를 한 파일로 묶은 번들이 작아집니다.
- 375123e: Leave out classes that nobody uses from ES5 bundles, as in bundles for newer targets.
- 637a18a: Fix "require_x is not defined" with `splitting` when a file imports a name of a CommonJS file in another chunk and does not use it.
- 7c023ea: Build minified ES5 bundles in which only unused code reads an imported `const` or class. The build stopped with `MissingLexicalInitializationOutputName`.
- e5634f6: Leave more out of bundles for older targets. A template string, an object with computed keys, a class or a function whose name is kept no longer stays in the bundle when nobody uses it, just because its form for ES5 calls something. The runtime helpers that only such code called go with it: `import { nanoid } from '@reduxjs/toolkit'` has 0.8 KB instead of 14 KB for ES5, and 0.4 KB instead of 2.7 KB for ES2015.
- d4073b4: Report the right line for an error in code that a hot update brought. Every position was one line too far down.
- fa3da89: using 정리 코드의 try/catch 본문/finally 블록 Scope와 실제 참조를 생성 시점에 연결하고, 이동하는 원본 바인딩·중첩 클로저의 정체성을 같은 semantic graph에서 보존합니다.
- d15a2a2: `using` / `await using` 낮추기의 여러 결함을 고쳤습니다 (#4730).
  - **es5·Hermes**: 블록·함수 본문·generator/async 안의 `using` 이 dispose 없이 `var` 가 되어 `[Symbol.dispose]` 가 호출되지 않았습니다.
  - **모든 낮추기 타겟**
    - `_stack`/`_error`/`_hasError` 가 고정 이름이라 중첩 블록이 바깥 스택을 덮어쓰고, 사용자 변수 `_stack` 과도 충돌했습니다.
    - 앞 블록(또는 이전 반복)에서 잡힌 에러 상태가 남아, 에러 없이 끝난 블록이 옛 에러를 다시 던졌습니다.
    - 첫 `using` 뒤의 함수 선언이 try 블록 안으로 들어가 앞쪽 문장에서 호출할 수 없었습니다(`g is not a function`).
    - 모듈 최상위 `using` 뒤의 `export` 가 try 안에 들어가 문법 오류가 났습니다.
    - `for (using x of …)` 헤더는 전혀 낮춰지지 않았습니다.

  ```js
  {
    using a = res();
    {
      using b = res();
    }
  } // 이전: 바깥 a 가 dispose 되지 않음
  ```

- d582088: Keep the value of a `var` that is declared in a loop inside of another loop, when functions in both loops use their variables. Lowering to ES5 stopped with "invalid transform semantic edit: InvalidSymbol", and React Native got `undefined` after the loops. Patterns such as `var { a } = b` lost their value in a single loop as well.
- 287badc: Build `catch (e) { var e = 1; }` for ES5 and React Native also inside of a loop whose variables are kept by a function, and give the caught value the new value inside of async functions and generators. The build was refused, or the old value stayed.
- e7bd302: Give every file its own variables after a save that only changes the order of files. Variables with the same name in different files are numbered in that order, and `watch()` kept old code for a file whose number had gone to another one, so `const same` of one file had the value of another.
- 3f76c6e: Reuse checked linker names on development server edits even when serving complete files to new tabs.
- 0a9faef: `watch()`와 `--watch`가 `minify`, `minifySyntax`를 켰을 때나 React Native 릴리스 빌드에서 두 번째 저장부터 `InvalidCrossChunkExport`로 실패하던 문제를 고쳤습니다.

  출력하면서 이웃한 선언을 합치거나 상수를 계산한 결과를 다음 빌드가 다시 쓰는 구문 트리에 그대로 적었습니다. 이제 모듈마다 사본을 만들어 출력합니다. `import * as x`를 객체로 쓰는 프로젝트에서 생겼고, 0.1.10에는 없던 문제입니다.

- 1872248: 패키지의 `module` 파일이 없어져 `main`으로 전환된 뒤, 파일을 복원해도 이전 코드가 남던 문제를 고쳤습니다. 감시 모드는 우선순위가 높은 진입 파일이 다시 생기면 해당 패키지를 다시 해석합니다.
- e78b336: 워커의 의존성 탐색에도 define 설정을 전달해 require.context 모드가 define인 경우 파일 목록이 비는 문제와 비활성 분기의 불필요한 context 탐색을 수정합니다.
- dcd234e: 기본값이 있는 매개변수를 받는 worklet 함수 선언이 모듈 밖에서 온 이름을 읽으면 빌드가 `invalid transform semantic edit: InvalidScope` 로 멈추던 문제를 고쳤습니다.

  ```js
  import { limit } from './limit';

  function clamp(value, low = 0) {
    'worklet';
    return Math.min(Math.max(value, low), limit);
  }
  ```

  Reanimated 4.8 에 이런 함수가 있어, Expo SDK 59 앱은 번들을 만들 수 없었습니다.

- aeb3c3e: 릴리스 빌드(`process.env.NODE_ENV` 이 `"production"`)의 worklet 에서 개발용 정보를 뺍니다. worklet 마다 원본 파일의 절대 경로(`__initData.location`), `__stackDetails`, `__pluginVersion` 이 들어가 있었습니다. 앱에 개발자 PC 의 경로가 남았고, worklet 을 만들 때마다 쓰지 않는 `Error` 도 하나씩 만들었습니다. 개발 빌드는 그대로입니다.
- c09dad5: An ES module that `import()` or `require()` loads into the same file can import external packages and Node modules. In ES module output its imports were gone, so `await import('axios')` failed with "url is not defined". In CommonJS output its functions could not read them. Exports like `export { x } from 'pkg'`, `export * from 'pkg'` and `import { x } from 'pkg'; export { x }` were missing.
- 0c27e5c: Run a file that `require()` reads, too, when it is imported through another file (`export * from "./time.js"`). Its exports were `undefined` for the importer: `up is not a function`.
- 71721cd: Fix "require_x is not defined" with `splitting` when an ES module that is loaded with `require()` or `import()` imports a CommonJS file of another chunk.
- 4d5c982: Fix two errors of `splitting` with `format: 'cjs'` when files are loaded both with `require()` and with `import()`: "**toESM is not defined" and "**export$1 is not a function" next to an `import()` of a CommonJS file, and "require_x is not defined" for a name of a CommonJS file in another chunk.
- 3aa6db4: React Native bundles are linked and shaken in a fraction of the time.
- f411ed0: `import * as ns from "./x"; export { ns }` works in a file that is loaded with `require()`, also with `--splitting` and `--preserve-modules`. The namespace was `undefined`, or the output declared a variable twice and could not be parsed.
- a6489e7: Read the exports of a file that `import` and `require()` both use correctly with `--splitting` and `--format=iife` (also `umd` and `amd`). They were `undefined` in other chunks (`time is not a function`).
- 687700d: `--minify` 가 함수 안의 `require()` 를 다른 함수의 호출로 바꾸던 문제를 고쳤습니다. 함수 안에서 불러온 CommonJS 모듈의 짧은 이름이 그 함수의 지역 이름과 겹칠 수 있었습니다. `debug` 처럼 함수 안에서 `require()` 하는 패키지가 minify 뒤 `Cannot read properties of undefined` 로 멈췄습니다.
- 1540d8a: 감싼 모듈의 함수에 파일 이름을 붙이지 않습니다. `__esm({ "a.js"() { … } })` 가 `__esm(() => { … })` 가 되어 번들이 작아지고 시작이 빨라집니다. 오류의 스택에 보이던 파일 이름은 없어지며, 위치는 소스맵이 알려 줍니다. 개발 빌드는 이름을 그대로 둡니다.
- 4127fca: 다운레벨된 async generator 에서 `yield*` 위임 중 `.return(v)` 의 `value` 가 유실되던 문제를 고쳤습니다 (#4700).

  ```js
  async function* inner() {
    yield 1;
    yield 2;
  }
  async function* deleg() {
    yield* inner();
  }
  const g = deleg();
  await g.next();
  await g.return('V');
  // 이전 (es2017 이하): { done: true }            ← value 유실
  // 현재:               { value: 'V', done: true }
  ```

  원인은 tslib 의 `__asyncDelegator` 설계였습니다 — `p` 플래그를 토글하는 방식이라 위임의 **완료값**을 실어 나를 자리가 없습니다(tslib 구현 그대로 바꿔치기해도 동일했습니다). esbuild 방식으로 바꿨습니다: `__await` 에 "이 await 는 `yield*` 에서 왔다" 표시를 더하고, `__asyncGenerator` 가 그 표시를 보면 resolved 값을 `{done, value}` 그대로 되돌리며 `return` 메서드를 보존해 재개합니다. `__asyncDelegator` 는 `__yieldStar` 하나로 대체돼 동기/비동기 대상을 모두 처리합니다.

  `for await … break`, `finally` 실행 순서, `throw()` 전파, `next(v)` 인자 전달은 이전에도 정상이었고 그대로입니다.

## 0.1.10

### Patch Changes

- bfb98cf: `zntc dev` 에서 JS 가 import 한 CSS 가 HTML 에 연결되지 않던 문제를 고쳤다 (#4660).

  CSS 파일은 outdir 에 정상 생성되고 HTTP 로도 서빙되는데, dev HTML 에
  `<link rel="stylesheet">` 가 붙지 않아 스타일이 적용되지 않았다.

  네이티브 watch 의 ready/rebuild 이벤트가 산출 경로 목록(`outputs`)에 JS 만 싣고
  `asset_outputs`(CSS bundle · worker chunk · file-loader 산출물)를 빠뜨린 것이 원인이다.
  일반 `build()` 경로는 이 둘을 합쳐서 돌려주는데 watch 경로만 빠져 있었다. dev 서버는 그
  목록을 보고 `<link>` 를 주입하므로, 목록에 없으면 파일이 디스크에 있어도 페이지에
  연결되지 않는다.

  이제 watch 경로도 `asset_outputs` 를 outdir 에 쓰고 이벤트 목록에 함께 싣는다.

- 757ccd9: `zntc dev` 에서 CSS Module / SCSS 와 plain `.css` 를 함께 import 하면 plain CSS 가 적용되지 않던 문제를 고쳤습니다 (#4675).

  dev 는 SCSS / CSS Modules 의 생성 CSS 만 페이지에 연결했습니다. plain `.css` 는 디스크에 미러돼 서빙까지 되는데 `<link>` 가 없어 도달하지 못했습니다.

  이제 **번들러가 실제로 따라간 CSS 목록**으로 링크를 겁니다. 디렉토리를 훑어 붙이면 import 하지도 않은 CSS 까지 적용되므로, 모듈 그래프에 들어온 것만 연결합니다. 같은 내용의 합본인 번들 CSS 는 중복이라 이 경우 연결하지 않습니다.

  CSS 를 고칠 때 해당 링크 하나만 정확히 갱신되는 것도 함께 고쳐집니다 — 예전에는 plain CSS 가 링크에 없어 "어느 링크인지 모름" 으로 떨어져 모든 stylesheet 를 다시 받았습니다.

- 0ab0b3e: `zntc dev` 에서 PostCSS 설정이 있을 때 번들 CSS 가 망가지던 문제를 고쳤습니다 (#4679).

  첫 CSS 편집에서 PostCSS 변환이 통째로 사라지고 그 뒤로는 갱신이 멈췄습니다. Tailwind 처럼 PostCSS 에 의존하는 설정에서는 저장 한 번에 스타일이 사라진 채 고정됐습니다.

  원인이 둘이었습니다. dev 에서는 번들러가 PostCSS 임시 트리를 입력으로 읽는데, CSS 를 고치면 그 트리에 원본이 덮여 쓰이고 처리 결과는 되돌아오지 않았습니다. 그리고 그 덮어쓰기가 파일을 교체해 macOS 의 파일 감시가 끊겼습니다 (#4682).

  부수 효과로, macOS 에서 **에디터의 원자적 저장**(임시파일을 쓰고 이름을 바꾸는 방식 — JetBrains IDE, `vim` 기본 설정, 많은 포매터가 이렇게 저장합니다) 이후 해당 파일의 변경이 영영 감지되지 않던 문제도 함께 해결됩니다. 이전에는 dev 서버를 재시작해야 했습니다.

- be5f0fb: `zntc dev` 에서 CSS import 를 지워도 스타일이 계속 적용되던 문제를 고쳤습니다 (#4671).

  링크 주입기가 추가만 하고 지우지 않아, JS 에서 `import './styles.css'` 를 없애도 `<link>` 가 HTML 에 남아 있었습니다. 이제 매 rebuild 마다 실제로 필요한 링크 집합에 맞춰 남은 링크를 지웁니다.

  주입한 링크에만 표시를 달아 구분하므로, `index.html` 에 직접 적어 둔 `<link>` 는 그대로 유지됩니다.

- e113dc9: dev 중 모듈이 잠시 사라졌다 돌아오면 다시 반영되도록 고쳤습니다 (#4683).

  `git checkout` / 브랜치 전환 / 파일 이동처럼 모듈이 잠깐 사라지면 빌드가 한 번 실패하는데, 그 뒤로는 파일이 돌아와도 **영영 반영되지 않았습니다**. dev 서버를 재시작해야 풀렸습니다.

  파일 감시자가 아직 없는 경로를 **조용히 버리던** 것이 원인이었습니다. 호출하는 쪽은 등록됐다고 알지만 실제 감시는 없는 상태가 남고, 이후 재등록 시도는 "이미 등록됨"에 막혀 되살아나지 않았습니다. 이제 없는 경로도 목록에 남겨 두고, 파일이 생기는 즉시 감시를 겁니다.

## 0.1.9

### Patch Changes

- 85922e3: `module.exports = <값>` 한 형태의 CJS 를 default import 할 때 `__toESM` 래퍼 한 겹을
  걷어내는 최적화가 **ESM importer 에서는 적용되지 않던 것**을 고쳤다.

  그 shape(`exports.x` 없음 · `__esModule` 없음)에서는 Babel 모드든 Node 모드든 `.default` 가
  `module.exports` 자신이라 `require_x()` 와 값이 같다. 그런데 importer 가 ESM 이면 축약을
  막고 있었다 — 그 조건은 "Babel 모드인가" 의 대용이었고(예전엔 interop 판정이 `isEsm()` 과
  동치였다) 축약의 유효 조건은 아니었다.

  실제 npm 패키지 58개를 번들해 보면 29개가 작아지고(패키지당 −17~−51 바이트) 실행 결과는
  전부 동일하다.

- 13c21ca: package.json `"module"` 필드로 해석된 ESM 빌드가 Babel 형식 CJS 를 default import 할 때
  함수 대신 네임스페이스 객체를 받던 문제를 고쳤다 (#4659).

  `@mui/material` 처럼 `"module"` 로 ESM 빌드를 노출하는 패키지에서 `TypeError:
createStyled is not a function` 으로 앱이 죽었다.

  `"module"` 은 **번들러 관례**("여기 ESM 빌드가 있다")이지 Node 의 `"type": "module"` 이
  아니다. Node 는 `"module"` 필드를 읽지 않으므로 그 파일은 Node 기준으로 여전히 CJS 이고,
  따라서 CJS default import 에 Node interop 의미(`import d from 'cjs'` → `d = module.exports`)를
  적용하면 안 된다. 이전엔 두 개념이 같은 `def_format` 값으로 접혀 있어 Node 모드
  (`__toESM(x, 1)`)가 켜졌다.

  이제 `ModuleDefFormat` 이 두 질문을 나눠 답한다 — `isEsm()`(ESM 구문으로 파싱할까)과
  `isNodeEsm()`(Node 가 ESM 으로 볼까). interop 판정만 후자를 쓴다. esbuild · rolldown ·
  rspack 셋 다와 결과가 일치한다.

- 7e3ea66: re-export 체인을 거쳐 온 CJS default 바인딩의 interop 모드를 **그 `export ... from` 문을 쓴
  모듈** 기준으로 판정하도록 고쳤다 (#4659 파생).

  `export { default as x } from '<CJS>'` 의 `x` 가 무엇인지는 그 문장을 쓴 모듈의 형식이
  정하는데, linker 가 re-export 체인을 평탄화하면서 중간 모듈을 버리고 **최종 소비자** 기준으로
  판정하고 있었다. `.mjs` 앱이 `"module"` 필드 패키지의 re-export 를 소비하면 Babel 이어야 할
  자리에 Node 모드가 박혀 default 가 함수 대신 네임스페이스 객체가 됐다.

  같은 CJS 를 서로 다른 형식이 import 하는 경우도 각자 제 모드를 받는다 — re-export 경유분은
  Babel, 직접 import 분은 Node. esbuild · rolldown · rspack 과 결과가 일치한다.

- e28ca9d: package.json 의 `"type": "module"` 이 **사용자 프로젝트 코드에는 적용되지 않던 것**을 고쳤다.

  판정이 `node_modules/` 경로에서만 동작해서, `"type": "module"` 인 앱의 `.js` · `.ts` 파일이
  CommonJS 를 default import 할 때 Node · esbuild · rolldown · rspack · webpack 과 다른 값을
  받고 있었다. 이제 Node 규칙대로 **가장 가까운 package.json** 이 판정을 끝낸다 — `"type"` 이
  없으면 그 자리에서 CommonJS 로 확정하고, 상위의 `"type": "module"` 이 하위 디렉토리를 덮지
  않는다.

  ### ⚠️ 동작 변경 — `"type": "module"` 프로젝트에서 Babel 형식 CJS 의 default import

  Babel 이 만든 CommonJS(`__esModule` 표시 + `exports.default`)를 default import 하면, 이제
  `exports.default` 가 아니라 **모듈 네임스페이스 전체**를 받는다. Node 의 ESM↔CJS interop
  명세 그대로다. 함수를 기대하고 바로 호출하던 코드는 런타임에 `... is not a function` 으로
  실패한다.

  ```js
  // 이전 (zntc 에서만 동작 — 다른 번들러·Node 에서는 이미 실패)
  import generate from '@babel/generator';
  generate(ast);

  // 이후
  import pkg from '@babel/generator';
  const generate = pkg.default ?? pkg;
  generate(ast);
  ```

  실물 npm 패키지 58개를 조사한 결과 영향받는 것은 아래 5개다. 나머지는 값이 바뀌지 않거나
  객체 → 객체 변화라 호출부에 영향이 없다.
  - `@babel/code-frame`
  - `@babel/generator`
  - `@babel/template`
  - `@babel/traverse`
  - `lines-and-columns`

  `.mjs` importer 와 `"type"` 없는 `.js`, package.json `"module"` 필드 경유 모듈의 동작은
  바뀌지 않는다.

## 0.1.8

### Patch Changes

- c6885f6: npm CLI 에서 `--outfile` / `--outdir` 만 **산출물 보류 게이트를 건너뛰던 것**을 고쳤다.

  `missing_export` · `ambiguous_export` 처럼 번들이 내부적으로 앞뒤가 안 맞는 에러에서는 세
  표면(stdout · `--outfile` · Zig CLI)이 모두 산출물을 내지 않아야 하는데, `--outfile` 경로만
  파일을 쓰고 있었다. 게이트 자체는 맞았지만 **디스크에 쓰는 주체가 둘**이었던 게 원인이다 —
  네이티브 `build()` 의 기본값이 `write: true` 라, JS 가 게이트를 평가하기 _전에_ 네이티브가
  이미 파일을 써 버렸다. 성공 경로에서는 네이티브와 JS 가 같은 파일을 두 번 쓰고 있었다.

  이제 `runBundle` 이 `write: false` 를 강제해 디스크 기록 주체를 JS 한 곳으로 모은다. 성공
  경로 산출물은 바이트 단위로 동일하다(outfile / outfile+map / outdir / splitting /
  splitting+map / minify+map 6구성 대조).

- f1c7dff: `zntc.config` 의 `alias` 가 app 모드(`zntc build .` / `zntc dev .`)에서 무시되던 문제를 고쳤다.
  `AppBuildOptions` 에 `alias` 필드 자체가 없어 config 의 alias 가 조용히 사라졌다 — 타입 · CLI
  전달 · NAPI 파싱 · app 빌드 옵션 구조체 네 표면에 배선했다.

  배열 형태 alias (`[{ find, replacement }]`) 도 고쳤다. 치환 결과를 native resolver 로 다시
  해석하지 않아 `{'@': '<abs>/src'}` 처럼 **디렉토리**를 가리키면 확장자가 안 붙어
  `No loader is configured for this file type` 로 죽었다. `@rollup/plugin-alias` 가
  `this.resolve()` 로 하는 것과 같이 한 번 더 해석한다. 아울러 CLI 의 config 병합이 배열에
  객체 스프레드를 해서 `{"0": {...}}` 로 형태를 깨뜨리던 것도 고쳤다.

  아울러 `buildSync` / app 빌드의 plugin hook 에도 native resolver 를 주입했다 — 예전엔
  `NapiSyncPlugin` 이 hook 컨텍스트를 넘기지 않아 sync 경로의 plugin 은 `this.resolve()` 를 쓸 수
  없었다. 이제 Object / Array 두 형태 모두 `build()` · `buildSync()` · app 빌드에서 동작한다.

  문서는 디렉토리 alias 의 target 에 **절대경로**를 쓰도록 표준 예제를 정리했다 (Vite · webpack ·
  esbuild · Rollup 모두 같은 관례).

- b3b8752: ESM-wrap 된 모듈에서 `function foo(){}; export default foo` 형태가 `var foo;` 와
  `function foo(){}` 를 동시에 top-level 로 내보내 브라우저 파싱이 `SyntaxError:
Identifier 'foo' has already been declared` 로 중단되던 문제를 고쳤다.

  `@mui/material` 의 `createTheme` 이 끌어오는 `@mui/utils/esm/clamp/clamp.js` 가 정확히
  이 형태라, MUI 를 쓰는 앱에서 번들은 성공하지만 브라우저가 로드하지 못했다. 진단도 없었다.

  두 경로가 같은 이름을 낸다 — 함수 선언은 `hoisted_stmts` 로, `export default` 는
  `hoisted_var_names` 로. 중복 제거가 `hoisted_var_names` **내부만** 봐서 둘 사이 충돌을
  못 잡았다. 호이스팅된 함수 이름을 함께 모아 같은 필터에서 걸러낸다 (#4574 가
  `helper_import_locals` 로 거른 것과 같은 자리).

- 9c531f6: `export default Math` 처럼 **전역을 default 로 내보내는** 모듈이 splitting 으로 별도 청크가
  되면 `export { Math as default };` 를 방출해 `SyntaxError: Export 'Math' is not defined in
module` 로 파싱이 실패하던 문제를 고쳤다. ESM 의 export specifier 자리는 **그 모듈에 선언된
  바인딩**만 받는다.

  전역 참조는 `unresolved_references` 로 판정해 `var <syn> = <global>;` 를 깔고 그 식별자를
  내보낸다 — CJS interop 이 쓰던 `materialize` 와 같은 기계다.

- cdf7c85: `return` / `throw` / `yield` 피연산자 앞에 줄 주석(`//`)이 오면 그 뒤 코드가 전부 주석에
  먹히던 문제를 고쳤다. `return`은 조용히 `undefined`를 반환하고, `throw`는 SyntaxError,
  `yield`는 `undefined`를 yield했다. JSX와는 무관하며 숫자·문자열·호출 등 모든 식에서 발생했다.

  이 세 키워드는 ECMAScript `NoLineTerminator` 제한이 있어 피연산자 앞에 줄바꿈이 오면 안 된다.
  그래서 선두 주석을 줄바꿈 없이 인라인으로 붙여 왔는데, 그 전략은 블록 주석에만 유효하다.
  이제 줄 주석이 선두에 있으면 **괄호로 감싼다** — 괄호가 줄바꿈을 안전하게 만들어 주석도
  살고 ASI도 안 끊긴다 (swc·babel과 같은 전략). 블록 주석 경로와 `#4042`의 군더더기 괄호
  제거는 그대로다.

  함께 고친 것:
  - `//` 주석 뒤에는 minify에서도 실제 개행을 쓴다. `writeNewline`이 minify에서 no-op이라
    `// @license` 같은 legal 줄 주석이 살아남는 경우 뒤가 전부 먹혔다.
  - 괄호가 멤버 접근의 대상일 때(`return ( /* c */ x ).y`) 안쪽 주석을 놓쳐 ASI가 나던 것도
    고쳤다. 출력의 가장 왼쪽 토큰까지 내려가 주석을 미리 소비한다.
  - 비어 있지 않은 블록의 마지막 statement 뒤 주석이 블록 밖으로 새던 것을 고쳤다 (`#4468`이
    빈 블록만 고쳐 둔 것의 짝). swc·babel·oxc 모두 제자리에 둔다.

- 4c18dfd: plugin 의 `onResolve` 가 `{ path, external: true }` 를 반환해도 무시되던 문제를 고쳤다.
  `PluginBuild.onResolve` 타입에 문서화된 필드인데 native 가 `is_external` 을 파싱만 하고
  쓰지 않아 일반 파일로 취급됐고, `No loader is configured for this file type` 로 죽었다.

  graph 쪽도 함께 배선했다 — plugin 이 반환한 `.external` 변종이 "미설계" 로 남아 있어
  넘기면 panic 에 걸렸다. 기존 phantom external 경로와 같은 기계를 쓰며, plugin 이 정한
  경로가 원문과 다르면 방출 지정자로 둔다.

  덕분에 배열 형태 alias 의 치환 결과가 external 로 판정되는 조합
  (`alias: [{find:'a', replacement:'b'}]` + `external: ['b']`)도 동작한다.

- 19944ac: 해석하지 못한 import 를 **번들 바깥에 있는 것으로 취급**하도록 고쳤다. 이전에는 출력 포맷과
  무관하게 `require(...)` 폴백을 방출해서, ESM/IIFE 출력이나 브라우저 타겟에서는 문법적으로
  성립하지 않는 번들이 나왔다. 그 번들은 로드 시점에 `require is not defined` 로 죽는데, 정작
  원인인 "패키지가 없다" 는 메시지에서 사라졌다.

  이제 ESM 은 `import`, CJS 는 `require`, IIFE 는 기존 "IIFE 포맷으로는 방출 불가" 진단으로
  각각 제 경로를 탄다. 런타임 메시지도 없는 패키지를 지목한다. 진단 등급은 그대로 error 다 —
  external 로 _방출_ 한다는 뜻이지 오탈자를 눈감아 준다는 뜻이 아니다.

  WASM `build()` / `buildChunks()` 는 해석 불가 import 가 있어도 출력을 반환한다. VFS 에
  `react` 를 올리지 않는 게 정상인 플레이그라운드에서 `jsx: "automatic"` 이 주입하는 런타임
  import 를 실패로 처리하면 JSX 자체를 쓸 수 없기 때문이다. 출력을 withhold 하는 건 번들이
  내부적으로 앞뒤가 안 맞을 때(export 충돌·모호·누락)뿐이다. 0.1.7 에서 이 구분 없이 막았던
  것을 되돌린다.

  CLI 의 산출물 방출 정책도 같은 규칙으로 통일했다. 이전엔 npm CLI(`bin/zntc.mjs`)는 에러가
  있어도 산출물을 냈고 Zig CLI(`zig build` 산출 바이너리)는 출력 전에 종료해 아무것도 내지
  않았다. 이제 둘 다 "번들이 내부적으로 앞뒤가 안 맞을 때만 보류" 로 같은 답을 낸다. exit code
  는 이와 별개로 에러가 있으면 1 이다.

## 0.1.7

### Patch Changes

- 9f04c3a: WASM VFS 번들러가 entry 의 import 를 해석하지 못해 multi-file 번들이 entry 만 담긴
  출력이 되던 문제를 고쳤다. resolver 의 파일 존재 판정은 `listDir` 로 채워지는 디렉토리
  캐시만 보는데, WASM 의 `VirtualFS.listDir` 이 항상 빈 목록을 반환해 모든 상대 import
  후보가 "없음" 으로 판정됐다. host `zntc_fs.listDir` ABI 를 실제로 구현하고,
  `VirtualFileSystem` 이 등록된 경로에서 디렉토리를 합성해 돌려준다.

  `access` / `statFile` / `realpath` 도 디렉토리를 인식하며, 디렉토리 성분이 없는 경로
  (`index.ts` 처럼 선행 `/` 없이 등록한 경우) 는 cwd 기준으로 해석한다.

  `build()` / `buildChunks()` 는 에러 진단이 있으면 부분 출력 대신 `null` 을 반환한다
  (CLI 의 "에러 있으면 출력 생략 + exit 1" 과 같은 계약). bundler ABI v6 → v7.

  또한 `./util` 처럼 **형제 파일과 동명 디렉토리가 함께 있을 때** 해석 순서를 고쳤다. 이전엔
  디렉토리 index(`util/index.ts`)가 형제 파일(`util.ts`)을 이겼는데, Node/TypeScript 는 물론
  esbuild·rolldown 도 전부 파일이 먼저다. pnpm package symlink root 를 위한 "디렉토리 먼저"
  carve-out 은 **양쪽(file+dir)에 등록된 ambiguous 후보** 로만 좁혔다 — symlink 케이스는 그대로
  동작한다. native(`@zntc/core`)와 WASM 양쪽에 적용된다.

## 0.1.6

### Patch Changes

- e3c8ac8: `zntc <file> --sourcemap` 이 낸 맵을 브라우저가 못 찾던 것을 고쳤다.

  세 가지가 겹쳐 있었다.
  - **`//# sourceMappingURL=` 주석이 안 붙었다.** 맵 파일은 나오는데 코드에 가리키는 줄이
    없으니 DevTools 가 맵을 아예 읽지 않았다. 쓰는 쪽이 손수 붙여야 했다.
  - **`--outdir` 로 내면 맵이 안 나왔다.** `-o` 일 때만 냈다 — `--sourcemap` 을 줘도
    조용히 무시됐다.
  - **맵의 `sources` 가 CWD 기준이었다.** `-o dist/x.js` 로 내면 브라우저가
    `dist/src/x.ts` 를 찾다 못 찾는다. 맵이 놓인 자리 기준으로 적는다(tsc·esbuild 와 같다).
    `file` 도 생성 파일 이름으로 채운다.

  모드도 문서대로 동작한다 — `linked`(기본)는 맵 + 주석, `external` 은 맵만,
  `inline` 은 맵 파일 없이 data URL 로 심는다(예전엔 inline 인데도 `.map` 이 따로 나왔다).

## 0.1.5

### Patch Changes

- 5593c0e: 증분(warm) 빌드에서 cross-module const 를 bake 한 소비자 모듈이 **provider 가 바뀌지 않아도 매번 reparse** 되던 perf 회귀 수정 (#4557, B-precise).

  ## 배경

  #4544(crude-b)는 cross-module const 를 AST 에 리터럴로 bake 한 소비자(`m.const_baked`)를 `module_store` 에서 **무조건 evict** → correctness(warm==cold)는 완전하나, provider 불변 시에도 매 warm(프로덕션 증분/watch) 빌드마다 그 소비자를 reparse 했다. cross-module numeric const 사용량에 비례(date-fns 38/304 = 12.5%, 대부분 lib 0).

  ## 수정 (B-precise)

  baked 소비자를 **캐시하되**, 각 소비자가 bake 한 값이 의존하는 **provider 경로 집합**(`const_providers` = canonical + 직접 import 대상)을 기록해 두고, warm 시작 시 `changed_files` 로부터 **전이 fixpoint** 로 provider 가 실제 바뀐 소비자만 evict:

  ```
  dirty = changed_files
  repeat: for each cached baked C: if C.const_providers ∩ dirty ≠ ∅: evict(C); dirty += C.path
  until no change
  ```

  provider 불변 → cache-hit(reparse 0). 전이 const 체인(`a→b→c`)은 `a` 변경 → `b` evict → `c` evict 로 자연 전파. `changed_files==null`(변경 정보 없음) 이면 보수적 전량 evict(= crude-b, correctness 안전).

  `const_providers` 소유권은 `import_specifiers` 패턴을 그대로 미러(Module=parse_arena 소유, CachedModule=store allocator dupe, freeCachedModule 대칭 해제).

  ## 검증

  reparse-count 직접 계측 유닛: provider 불변 warm → baked 소비자 cache-hit(reparse 0, crude-b 는 여기서 reparse), provider 변경 warm → evict/reparse. 전이 체인 fixpoint(warm==cold). 기존 #4544 stale 가드 유지, GPA leak/double-free 0.

  ## 한계

  re-export 다단 체인(중간 barrel 재-export 대상 변경)은 `{직접, canonical}` 만 수집이라 놓칠 수 있음 — 후속(`resolveExportChain` 전체 체인 수집).

- 413e86b: CSS `@import "base.css"` 의 `./` 없는 지정자가 tsconfig `paths` 에 가로채여 전혀 다른
  스타일시트가 번들되던 문제를 고쳤다 (#4611).

  catch-all `paths`(`"*": ["src/*"]`) 가 있으면 `@import "vars.css"` 가 형제 스타일시트 대신
  `paths` 가 가리키는 파일로 갔다. `@import "./vars.css"` 는 형제로 가므로 **같은 URL 을 가리키는
  두 표기가 서로 다른 스타일시트**가 됐다 — 진단 0건.

  `@import` 레코드에 전용 kind(`css_import`)를 도입해 `url()` / `new URL()` 과 같은 URL 참조
  축으로 편입했다. JS 의 `import "normalize.css"` 는 종전대로 npm 패키지로 해석된다 — 예전엔
  둘이 같은 kind 라 규칙을 나눌 수 없었다.

- 69dcc34: `externalAlias` / `--external-alias:K=V` 추가 — external 로 남는 지정자를 **다른 이름으로 방출**한다 (#4616).

  rollup `output.paths` / webpack object-form `externals` 대응. `alias` 와 달리 **해석에는 관여하지
  않고** 이미 external 로 확정된 지정자를 출력에 쓸 때만 이름을 바꾼다.

  ```bash
  zntc --bundle src/main.ts --external crypto --external-alias:crypto=crypto-browserify
  # → import { x } from "crypto-browserify"
  ```

  브라우저용 shim 을 번들하지 않고 이름만 갈아끼울 때 쓴다. 종전에는 `--external:crypto` 가 원문
  `crypto` 를 방출해 브라우저가 해석에 실패했고, `--external:crypto-browserify` 는 external 판정이
  원문 기준이라 매칭되지 않고 그냥 번들됐다.

- 7b7afd9: external 모듈에서 re-export 하면 산출물이 파싱 불가가 되거나 재export 가 사라지던 문제를 고쳤다 (#4621).
  - `export { x } from '<external>'` → 예전엔 바인딩 없는 `export { x };` 만 나가 **SyntaxError**.
    이제 `import { x } from "…"; export { x };`
  - `export * from '<external>'` → 예전엔 **통째로 사라짐**. 이제 그대로 통과.
  - `export * as ns from '<external>'` → namespace import + export 로 편다.

  esbuild·rolldown 실측과 일치한다.

- 3efda7c: 증분(warm) 빌드 emit 캐시의 fingerprint 누락 홀 2종 수정 (#4545) — provider 상태가 바뀌어도 소비자 emit 이 stale 하게 재사용되던 under-invalidation.

  ## 홀 2 — node/babel interop mode

  소비자가 CJS provider 를 `__toESM(require_X(), 1)`(node) vs `__toESM(require_X())`(babel) 로 낮추는데, 이 모드는 provider 의 **첫 importer def_format**(`cjsInteropIsNode`)으로 정해진다. importer-방향 의존이라 dep-방향 Merkle deep-fold 가 못 잡아, 첫 importer 의 def_format 이 바뀌면 그 provider 를 소비하는 다른 소비자가 stale. `emitFingerprint(m)` 에 `wrap_kind == .cjs` 게이트(emit 과 동일)로 interop 모드를 folding.

  ## 홀 3 — shared-ns 합성 var 이름

  `import * as ns` 의 합성 ns var 이름(`t_ns`→`t_ns_2`)은 전-모듈 path 충돌 rank 로 정해지는데 local fp 에 없었다. 충돌 구성(동명-base 모듈 추가/삭제)이 이름을 바꾸면 `ns.member` 참조 소비자가 stale. `sharedNsVarNameHash`(base name + 충돌 rank)를 target 모듈 `emitFingerprint` 에 folding.

  ## 단조 안전

  두 입력 모두 fp 에 **추가만** 하며 graph 상태의 결정적 함수라, 항상 "더 많이 감지"(새 false-hit 불가). SCC back-edge 홀(#4545 홀 1)은 Tarjan 축약 재작성이라 범위 밖(별도).

  ## 검증

  fp-unit(load-bearing: interop flip → provider fp 변화·non-cjs 불변, rank 0→1 → target fp 변화) + warm==cold emit-byte(shared-ns 충돌 후 소비자 재사용) + 기존 #4535 Merkle 가드, GPA leak 0.

- 43ad307: `<_ns/>` 처럼 소문자로 시작하지 않는 bare JSX 태그의 참조가 안 잡혀 대상 import 가 통째로
  tree-shake 되던 문제를 고쳤다 (#4599 잔여분).

  analyzer 가 bare 태그를 `isUpper(name[0])` 일 때만 변수 참조로 resolve 해서, `_ns`/`$x` 처럼
  밑줄·달러로 시작하는 태그는 참조가 보이지 않았다. 선언 없는 `<_ns/>` 가 방출됐다.

  JSX 관례(babel·tsc·esbuild·rolldown 공통)에서 intrinsic 은 **소문자로 시작하는 태그뿐**이므로,
  판정을 "소문자로 시작하지 않음" 으로 바꿨다. `<div>` 같은 intrinsic 은 종전대로 문자열 태그다.

- 9274e02: namespace 멤버 분석이 **부분** 집합을 반환할 때 `binding_scanner` union 을 덮어써 export 가
  누락될 수 있던 문제를 고쳤다 (#4600).

  기존 가드는 결과가 **정확히 비었을 때만** 이전 결과를 유지했다. symbol-aware 분석이 일부만
  잡으면 union 에만 있던 멤버가 tree-shake 돼 namespace getter 가 dangling 됐다 — `counter$4`
  계열 증상의 부분 케이스. 이제 두 결과를 합친다.

  번들 크기 영향은 실측 0 (합성 픽스처 전체 동일, axios·chalk·clsx `--minify` 각 +0 B).

- 2686be2: `--preserve-modules --format=cjs` 에서 **재할당되는 export 바인딩**(`export let A = 0; A = 1`)의 live-binding 을 rollup parity 로 수정 (#4587 target a).

  ```js
  // a.mjs  export let A = 'init'; A = 'vA'; console.log(getB())
  // b.mjs  import { A } from './a.mjs'; export function getB(){ return A + B }
  // 수정 전: undefinedvB   /  수정 후: vAvB
  ```

  ## 근본

  cjs 가 export 바인딩을 로컬 `var A` + 모듈 끝 `exports.A = A`(스냅샷) 으로 낮춰, 소비자는 `const {A}=require()` 로 import 시점 스냅샷, provider 는 끝에서 한 번만 반영 → 순환/재할당에서 `undefined` 를 박제한다(ESM 은 live binding). 격리 실험으로 **양쪽 다 라이브여야** 정답이 나옴을 확인.

  ## 수정 (rollup parity)

  재할당 바인딩(`write_count > 0` · `let`/`var` · 비 const/class/function · identity export · 단순 선언)을 **`exports.A` 저장소**로 낮춘다:
  - provider: 선언 `let A = 0` → `exports.A = 0`, 읽기/쓰기/compound/update/shorthand 를 `exports.A` 로 rewrite(codegen renames 재사용), 모듈 끝 `exports.A = A` skip.
  - consumer: 재할당 심볼은 `const ns = require(...); ns.A`(라이브 접근), 비재할당은 현행 구조분해 유지.

  `const`/`class`/`function` 은 손대지 않는다 — 각각 현행·#4584 hoist 를 유지해 TDZ·const 보호·mangle·자기참조 사이드 이펙트를 회피(rollup 도 이 층은 exports-as-storage 를 안 한다).

  ## 스코프 밖(문서화된 한계)

  `const`/`class` 의 순환-중-읽기(rollup 도 실패), aliased export(`export { A as B }`), destructuring export, re-export 체인 라이브 전파는 이번 범위 밖 — 전부 현행 동작 유지(무크래시).

- 040b4be: `url()` / `new URL()` 참조가 **디렉토리 symlink** 를 파일로 잡아 빌드가 죽던 문제를 고쳤다 (#4612).

  `DirEntryCache` 는 readdir 만으로 symlink 대상이 파일인지 디렉토리인지 알 수 없어 files·dirs
  양쪽에 등록한다. 그래서 참조 대상 자리에 디렉토리 symlink 가 있으면 그걸 파일로 넘겼고, 읽기
  단계에서 `ZNTC0200 Cannot read file` 로 **빌드 전체가 죽었다** — 해석 실패는 warning + 원문
  유지가 맞는 동작인데 fatal 이 됐다.

  이제 `.css_url` / `.worker` 는 디렉토리 후보를 거부한다. 판정은 **철자가 아니라 kind** 에
  걸리므로 `url(logo.png)` 와 `url(./logo.png)` 가 같이 동작한다. dir 로도 등록된 후보만
  `statFile` 로 확정하므로 파일 symlink 는 종전대로 이긴다.

- 19f9445: 한 줄짜리 블록 안 주석 뒤로 소스맵이 통째로 한 줄씩 밀리던 것을 고쳤다.

  `if (v) { /* 주석 */ }` 이나 `catch { /* 무시 */ }` 는 여러 줄로 펴진다. 이때 블록을
  닫기 전에 주석이 남긴 줄바꿈을 버퍼에서 되감는데(`trimTrailingBlankForBlockClose`),
  버퍼만 줄이고 `gen_line` 은 그대로 두어 그 뒤 모든 매핑이 실제보다 한 줄 뒤에 박혔다.
  파일 하나에 그런 블록이 여럿이면 어긋남이 쌓인다.

  되감으면서 지운 줄바꿈만큼 `gen_line` 을 되돌리고 `gen_col` 을 다시 센다.

  증상은 DevTools 에서 어긋난 줄로 뛰거나, 첫 실행문 자리에 매핑이 아예 없어 보이는
  것이었다. 회귀 시험 둘을 붙였다.

- bd2fcaf: 소스맵의 열을 UTF-16 단위로 센다 — 한글·이모지가 앞에 있는 줄에서 열이 밀리던 것을 고쳤다.

  소스맵 v3 의 열은 바이트가 아니라 UTF-16 단위인데, 지금까지 UTF-8 바이트로 셌다.
  한글 한 글자가 3, 이모지가 4로 세어져 그 줄의 매핑이 통째로 오른쪽으로 밀렸고,
  심하면 그 줄 길이를 넘는 열이 나왔다.

  ```
  원본 열 범위 밖: sig.ts 280줄 49열 (그 줄 길이 44)
  ```

  DevTools 는 한글 문자열 한가운데를 짚었고, 열 기반 도구(Sentry 등)도 어긋났다.
  - 출력 열: `writer.write`/`writeByte` 가 바이트 대신 UTF-16 단위를 더한다.
  - 원본 열: 줄 머리부터 같은 셈으로 훑는다. 한 줄에 매핑이 여럿이라 마지막으로
    센 자리를 기억해 이어 세므로, 줄마다 앞부분을 다시 훑지 않는다.

  한글 줄·이모지 줄(서로게이트 쌍) 회귀 시험을 넣었다.

- 5e3bcbf: IIFE 번들에서 top-level await + `--target < es2022` 가 `ReferenceError` 를 내던 문제를
  고쳤다 (#4598 부분).

  TLA 다운레벨을 모듈 단위 래핑 대신 **청크 레벨 async factory** 에 위임한다. 모듈 단위로 감싸면
  `export` 가 래퍼 밖에 남아 스코프가 갈리고, 같은 번들 소비자도 래퍼 밖 최상위에 놓여 값을 못
  본다(scope-hoisted 출력이라 live binding 이 없다).

  ⚠️ **IIFE + async 지원 타겟에만** 적용한다. UMD/AMD/CJS 는 async factory 를 만들지 않고,
  es5 는 factory 가 generator 여야 하는데 `for await` 다운레벨과 충돌한다.

- cc1f6de: `--target < es2022` 에서 top-level await 산출물이 **타겟 엔진에서 파싱조차 안 되던** 문제를
  고쳤다 (#4598). React Native 는 Hermes 가 거부해 앱이 아예 뜨지 않았다.

  `es2022_tla.lowerProgram` 이 `export const x = await f()` 를 건너뛰어 await 가 최상위에
  남았다. 이제 그 선언(과 그 바인딩에 의존하는 후속 선언)을 async IIFE 로 옮기고, `__esm`
  factory 가 **초기화 완료 promise** 를 돌려주도록 해 소비자가 기다릴 수 있게 했다.

  ⚠️ await 와 무관한 export 는 지연하지 않는다 — `await …;` 뒤의 `export const NAME='hello'`
  까지 옮기면 소비자가 `undefined` 를 읽는다.

  남은 범위: es5(Hermes preset)는 소비자 체이닝이 필요해 값이 아직 `undefined` 다(파싱은 정상).
  `require()` 로 TLA 모듈을 소비하는 위상은 Node 도 `ERR_REQUIRE_ASYNC_MODULE` 로 거부한다.

- 593f4fe: #4598 TLA 위임의 구멍 두 개를 막았다.

  **1) code splitting 청크가 파싱조차 안 되던 회귀.** splitting 의 IIFE 청크는 async factory 가
  아니라 `__zntc_register({"m.js": function(exports, module, require) {...}})` — plain function
  이다. 위임하면 `await` 가 그 안에 그대로 들어가 **청크 전체가 SyntaxError** 였다. splitting 은
  위임 대상에서 뺀다. 모듈 단위 래핑은 #4598 로 여전히 깨져 있지만 최소한 파싱은 된다.

  **2) worker 서브빌드가 부모 format 으로 판정하던 문제.** worker 는 부모가 esm/cjs/umd 여도
  자신은 iife 로 방출된다. 부모 format 으로 판정하면 같은 worker 파일이 부모에 따라 깨졌다 안
  깨졌다 했다 — `const val = v + 1;` 이 async 래퍼 밖에 남아 `ReferenceError: v is not defined`.
  이제 worker 는 자기 방출 format(`workerFormat()`)으로 판정한다.

- 2b6eaa6: tsconfig `paths` 가 node_modules 안 의존 패키지의 import 에도 적용되던 문제를 고쳤다 (#4607).

  catch-all `"*": ["src/*"]` 을 쓰면 의존 패키지가 자기 의존성 대신 앱 소스를 먹었다 — 그 파일에
  해당 export 가 없으면 런타임 TypeError, 있으면 조용히 다른 모듈이 번들됐다. tsc 는 `paths` 를
  그 tsconfig 의 program 에 속한 파일에만 적용하고 기본 `exclude` 가 node_modules 다.
  esbuild·rolldown 실측도 동일하다.

  이제 importer 디렉토리가 `node_modules` 세그먼트 아래면 `paths` 를 적용하지 않는다. 워크스페이스
  패키지처럼 node_modules 에 **심링크만** 걸린 경우는 실제 경로가 밖이라 종전대로 `paths` 를 받는다.

- ba6790e: CSS `url()` / `new URL()` 의 bare 지정자가 스타일시트 형제 파일보다 tsconfig `paths` 를 먼저 타던 문제 (#4604).

  ## 증상

  catch-all `paths`(`"*": ["src/*"]` — 실사용 패턴)가 있으면 `url(logo.png)` 가 paths 에 가로채여
  스타일시트 형제 파일 대신 전혀 다른 디렉토리의 파일이 자산으로 방출됐다. 같은 URL 을 가리키는
  `url(./logo.png)` 는 형제로 가므로 **두 표기가 서로 다른 파일**이 된다 — 진단 0건, 자산 2개.
  `new URL('w.js', import.meta.url)` 도 같은 형태로 worker 청크가 2개 생기고 한쪽이 잘못된
  소스로 빌드됐다.

  ## 계약 변경 (동작이 바뀝니다)

  `.css_url` / `.worker` 의 bare 지정자 해석 순서가
  **`--alias` > 형제 파일 > tsconfig `paths` > node_modules** 로 바뀐다.

  전엔 형제가 맨 뒤(패키지·paths 실패 시 폴백)였다. esbuild 를 같은 픽스처로 실측한 결과
  형제가 앞서고, 형제가 없을 때만 `paths`·패키지로 간다. `url(pkg/img.png)` 가 node_modules
  자산을 가리키는 동작과 `url(@/assets/logo.png)` 가 `paths` 로 해석되는 동작은 **그대로**다.

  형제는 **정확히 그 이름의 파일**일 때만 이긴다 — 확장자 붙이기나 `.js`→`.ts` 매핑, RN `@2x`
  variant, 디렉토리 인덱스로는 이기지 않는다. 즉 `url(x.png)` 옆에 진짜 `x.png` 가 있을 때만
  결과가 바뀐다.

  다음은 형제 우선에서 **제외**된다 (명시적 사용자 지시가 파일 존재 여부로 뒤집히면 안 된다):
  `--alias` 가 걸린 지정자, 패키지 `browser` 필드가 remap 한 지정자, `--fallback:K=false` 로
  끈 지정자, `block_list` 에 걸리는 후보.

  CSS `@import` 은 아직 이 순서가 아니다 (#4611).

  `--alias` 는 종전대로 형제보다 우선한다 — 사용자가 명시한 강제 재작성이 동명 파일의 존재
  여부로 뒤집히면 안 되기 때문이며, esbuild 도 같다. `--packages=external` 의 "bare = 패키지"
  자동 규칙도 종전 그대로다.

  ## 구현 노트

  지정자 철자를 **재작성하지 않는다.** `ResolveCache` 가 kind 와 철자를 보고
  `Resolver.url_relative` 를 켜면 resolver 가 탐색 순서만 바꾼다. `"./" ++ spec` 을 만들어
  resolve 를 다시 돌리는 방식은 alias·`--fallback`·패키지 `browser` 필드·external 패턴·캐시
  키가 전부 다른 철자를 보게 돼 각각 어긋난다.

## 0.1.4

### Patch Changes

- 4cd691e: CJS interop 잔여 결함 3건 수정 (#4510). #4494(크로스-청크 CJS 의 **직접** named/default import)가 못 덮은 표면들로, 셋 다 별개 루트커즈다.
  1. **크로스-청크 `import * as ns from './x.cjs'`** — namespace 합성 경로는 #4494 의 크로스-청크 심볼 등록 기계를 타지 않아 소비자 청크에서 `require_X` 썽크가 undefined 였다. 합성 ns 도 provider 청크의 썽크를 크로스-청크 심볼로 등록한다.

  2. **비-식별자 멤버명** — `import { 'foo-bar' as x } from './x.cjs'` 가 `require_x()."foo-bar"` 로 방출돼 **문법 오류**였다. splitting 없이도 실패하는 preamble-writer 버그로, bracket 표기(`["foo-bar"]`)로 수정.

  3. **동적 import 의 `.default`** — `(await import('./x.cjs')).default` 가 undefined 였다. 동적 경로가 `__toESM` 의 default 합성을 거치지 않았다.

  전부 빌드 exit 0 · 파싱 통과 · **실행만** 실패하는 계열이라 실행 스모크로 가드했다.

  추가(코드리뷰): 2번(비-식별자 멤버명) 수정으로 quoted 이름이 CJS interop 배선을 타게 되면서 **새 구멍**이 드러났다.
  - `import { "default" as d } from './x.cjs'` — ES2022 arbitrary module namespace name. binding_scanner 는 이름을 **따옴표째** 저장하는데(`"\"default\""`) default 판정 3곳이 bare `"default"` 와만 비교해서, 이 형태가 default-interop 을 통째로 비껴가 `require_x()["default"]` = **undefined** 가 됐다. 수정 전에는 `require_x()."default"` 라는 **문법 오류**(loud)였는데 2번 수정이 그걸 valid-but-wrong 으로 바꿨다. 판정을 `preamble_writer.isDefaultExportName` 단일 소스로 묶었다 (node/esbuild 는 `import d from` 과 동일 취급).
  - cross-chunk 공개명 sanitize 가 **CJS owner 분기에만** 걸려 있었다. ESM 재-export 로 로컬명이 없으면 quoted export 명이 그대로 전역 이름이 되어 `var "a-b"` — 파싱 불가. 비-CJS 분기에도 적용했다.
  - 새 `preamble_writer_test.zig` 가 **어디서도 import 되지 않아** Zig 테스트 discovery 에 안 잡혔다(회귀 가드 5건이 CI 에서 아예 안 돌고 있었다). `bundler/mod.zig` 에 등록.

- 345d2cc: `--splitting --format=cjs --minify`(및 iife/umd/amd) 에서 **여러 entry 가 공유하는 `--run-before-main`** 이 common 청크로 갈 때, 그 wrapper init 명(`init_setup`)이 mangle 돼 `TypeError: init_setup is not a function` 나던 것 수정 (#4586).

  ```js
  // common chunk (minify): var n = __esm({...}); exports.n = n;   // init_setup → n 으로 mangle
  // entry a.js:            const { init_setup } = require("./chunk.js"); init_setup();  // ← undefined
  ```

  ## 근본

  per-chunk mangler 가 common 청크에서 RBM 의 wrapper init(`esm_init`)을 짧은 이름(`n`)으로 mangle 하는데, entry 청크의 RBM cross-import(`emitRunBeforeMainCrossImports`)는 **canonical `init_setup`** 을 참조한다. RBM 은 entry 가 cross-chunk 로 그 init 을 참조하는 유일 케이스인데, 일반 cross-chunk export 처럼 `exported` 집합에 등록되지 않아 mangle 후보 제외에서 빠졌다(#4579 계열 per-chunk rename_table 타이밍).

  ## 수정

  `collectUnifiedInput`(mangle 후보 수집)에서 **run_before_main 모듈의 wrapper init/require 를 mangle 후보에서 제외**(canonical 유지) — require_X 가 canonical 로 남는 것과 동형. RBM 은 드물어(RN 전용) canonical 유지의 size 비용은 무시 가능.

  추가로, `--runtime-polyfills=auto`(core-js) 로 주입되는 폴리필 RBM 도 같은 발산이 있었다:
  `graph.run_before_main_files` 미러가 폴리필 merge **전** 에 스냅샷돼(bundler.zig 1323) 폴리필 root 를 놓쳤고, mangle 제외가 stale 미러를 봐서 `require_core_js_modules_es_array_at is not a function` 로 터졌다.
  폴리필 merge 지점에서 **미러를 merged 리스트로 동기화**해 근본 해소. 제외 판정은 RBM 인덱스 집합을 **루프 전 1회** 구축해 O(1) 조회(findModuleByPath 를 per-symbol 재계산하던 O(mod×sym×rbm×N) 제거).

  ## 검증
  - `reg-split-shared-rbm.test.ts`: cjs/umd/iife `--minify` 직접·로드-순서 실행이 `SETUP_DONE`(이전엔 파싱만 검증).
  - 폴리필 RBM: 2-entry `--splitting --format=cjs --minify --runtime-polyfills=auto --runtime-target='safari 5'` 직접 실행(수정 전 `require_core_js_... is not a function` → 수정 후 정상).
  - splitting(cjs/iife/umd/amd)·polyfill-rbm·preserve-modules-minify·manual-chunks 통합 + zig 전체 무회귀.

- d916ea3: `--minify` 시 CJS 모듈이 많으면 **모듈 게터가 CJS 래퍼 파라미터에 섀도잉되어** 런타임에 죽던 버그 수정 (#4491).

  ```
  TypeError: $m is not a function
  ```

  CJS 래퍼는 고정 파라미터 이름을 쓴다 — `$c(($e, $m) => { /* 모듈 본문 */ })`. 그런데 mangler 가 `$m` 을 예약하지 않아, 모듈이 많아져 이름 풀이 `$` 영역까지 내려오면 **모듈 게터에 `$m` 을 배정**했다. 그 게터를 다른 CJS 래퍼 안에서 참조하면 래퍼의 `$m` 파라미터(= module 객체)가 게터를 가린다.

  `highlight.js@11` 은 언어 모듈이 190개 이상이라 자연히 이 조건에 걸렸다. **빌드 exit 0 + 산출물 파싱 통과 + 실행만 실패** 라, 산출물 재파싱 게이트로도 못 잡히는 계열이다 — 번들을 실제로 실행하는 스모크 게이트를 함께 추가했다.

- 43245e6: `--splitting` 에서 **다른 청크의 CJS 모듈을 직접 import** 하면 실행이 `ReferenceError` 로 죽던 버그 수정 (#4494).

  ```
  shared/single.cjs : module.exports = { tag: "singleton" };
  shared/same.js    : import single from "./single.cjs";   // 공통 청크에 안착
  a.js              : import single from "./single.cjs";   // 별도 동적 청크
  ```

  → `ReferenceError: require_single is not defined`. 빌드는 exit 0, 산출물도 전부 파싱을 통과하고 **실행만** 실패했다 (named import 도 동일).

  소비자 청크가 per-importer interop preamble(`var single = require_single();`)을 냈는데, `require_X` 썽크는 provider 청크에만 있고 export 되지도 않는다(minify 후엔 이름도 다름).

  **원인** — 직접 CJS import 가 cross-chunk 심볼로 등록되지 않았다. CJS 는 정적 export 가 없어 `resolveExportChain` 이 null → resolved binding 이 없고, `computeCrossChunkLinks` 가 그 바인딩을 통째로 skip 했다. 그래서 provider 는 interop 값을 export 하지 않았고 #4120 의 "cross-chunk CJS-interop 소비 억제" 게이트도 전역 공개명을 못 찾아 발화하지 않았다(re-export 경유 `export {default} from './a.cjs'` 만 등록돼 정상 동작). 이제 직접 import 도 canonical(CJS)+export 명으로 등록해, provider 청크가 interop 값을 materialize/export 하고 소비자는 일반 cross-chunk import 로 받는다.

  같이 고친 것 (멤버명이 cross-chunk 공개명이 되면서 드러난 인접 결함들):
  - **CJS 공개명을 합성명으로** (`default$single` / `named$second`). 예전엔 멤버명을 그대로 청크 top-level 식별자로 썼는데, 그러면 `exports.Buffer` 같은 멤버가 청크 안의 진짜 전역 `Buffer` 를 가리고(`Buffer.from is not a function`), 동명 청크 로컬(`const named`)과 `var`↔`const` 재선언 SyntaxError 를 냈다.
  - **CJS owner 는 항상 materialize**. 예전엔 "동명 로컬이 있으면 interop 불요" 로 판단했는데, 그 로컬은 `__commonJS` 클로저 _안_ 심볼이었다 — minify 시 `export { o as tag }` 로 클로저 스코프 이름을 노출해 `SyntaxError: Export 'o' is not defined`. (#4120 re-export 경로에도 있던 선재 버그.)
  - dev/lazy 의 cross-chunk 전역명 override 가 CJS 클로저 내부 심볼을 개명하던 문제.

  provider 가 실제로 materialize 하지 못하는 구성(preserve-modules, 비-ESM 포맷 + provider 가 entry 청크)에서는 **등록하지 않는다** — 소비자만 preamble 을 억제하면 값이 조용히 `undefined` 가 되어, 기존의 시끄러운 ReferenceError 보다 나빠지기 때문이다.

- c0cc120: 코드 스플리팅 + `--minify` 에서 **같은 청크 안의 참조가 자유 변수로 남아** 런타임에 죽던 버그 수정 (#4492).

  ```
  ReferenceError: second is not defined
  ```

  크로스-청크 전역 일관 네이밍(#4101)이 import 참조를 재작성할 때, **소비자가 provider 와 다른 청크인지 검사하지 않았다.** 전역명 맵은 `(canonical module, export)` 키라 "다른 **어떤** 청크가 이 심볼을 소비하는가" 만 말해준다 — 누가 묻는지는 모른다. 그래서 provider 와 **같은 청크**에 있는 소비자까지 그 청크 바깥에서만 존재하는 공개명(`exports.second` 의 좌변)으로 본문을 재작성했다. `minify_identifiers` 로 로컬이 `n` 으로 mangle 되면 `second` 는 선언이 없는 자유 변수가 된다.

  형제 호출부(CJS interop / entry exports)는 이미 `isCrossChunkConsumer` 로 게이트하고 있었다. 게이트가 빠진 곳은 **세 곳** — named import 의 본문 참조 rename, `importBindingName`(CJS/wrapped preamble), 그리고 `import * as ns` 의 멤버 재작성이다.

  materialize 된 ns 객체의 **getter** 에도 같은 결함이 남아 있지만 이번 수정에 포함하지 않았다 — 그 경로는 참조 이름이 아직 deconflict 되기 전이라 전역명을 그 대리물로 쓰고 있어, 순진하게 게이트하면 동명 const 두 개가 collapse 된다 (#4101 회귀). 별도 이슈(#4502)로 분리.

  `mermaid` 를 `--minify` 로 번들하면 d3-time 의 `second` 가 정확히 이 형태로 깨졌다. **빌드 exit 0 + 산출물 104개 전부 파싱 통과 + 실행만 실패**라 재파싱 게이트로는 못 잡힌다 — 번들을 실제로 실행하는 스모크를 함께 추가했다.

- 5b8b6b2: `--splitting` 에서 raw `require("./x.cjs")` 한 CJS 가 common chunk 에 안착하면 그 `require_X` 썽크가 cross-chunk 미노출돼 `ReferenceError` 나던 버그 수정 (#4541).

  ## 증상

  raw `require("./x.cjs")` 로 다른 청크의 CJS 를 참조하면, 소비자 청크는 `import "./chunk"`(side-effect)만 하고 `require_X()` 를 **import 없이** 참조 → provider 청크에만 있는 `require_X` = free variable → `ReferenceError: require_X is not defined`. 빌드 exit 0 · 파싱 통과 · 실행만 실패.

  ## 루트커즈

  `computeCrossChunkLinks`(chunk.zig)는 cross-chunk 심볼을 **`import_bindings` 순회**로만 등록한다. raw `require()` 는 ImportBinding 이 없어(`kind=.require`) `require_X` 가 `exports_to`/`imports_from` 에 안 들어간다(chunk-level 의존 edge=side-effect import 만 생성). `import` 경로(#4494/#4522)는 provider 가 interop 값을 materialize+export 하지만, raw-require 는 그 경로를 안 탄다. wrapper 심볼(`require_X`, scope_id=.none)은 rename 풀에도 없어 심볼 기계가 구조적으로 못 본다.

  ## 수정

  esbuild/rolldown 동형 — provider 가 썽크를 **export**, 소비자가 **import** 후 `require_X()`. raw `require` 는 **lazy**(호출 시점 평가)라 import-path 의 eager materialize(`default$X=require_X()`)를 재사용하지 않고 썽크 자체를 넘긴다.
  - `Chunk.wrapper_cross_exports`/`wrapper_cross_imports` 필드 추가 — import-path 의 exports_to/imports_from(export명 키) 기계와 분리(래퍼는 export명이 없음).
  - `computeCrossChunkLinks` 에 raw-require 루프: `kind==.require` + CJS 타겟 + 다른 청크면 provider 에 export 표시·소비자에 import 표시.
  - provider emit: `export { <로컬> as require_X }`(esm) / `exports.require_X = <로컬>`(cjs). ⚠️ `--minify` 는 provider 본문 선언을 mangle(`r`)하나 소비자는 canonical `require_X` 로 import·호출 → **로컬(mangled)→공개(canonical) aliasing** 으로 3자 일치.
  - 소비자 emit: `import { require_X }`(esm, live binding) / cjs 는 **lazy forwarding**(`require("...");` side-effect + `const require_X = function(){ return require("...").require_X.apply(this,arguments); }`) — `const{require_X}=require(...)` 구조분해는 CJS↔CJS cross-chunk 순환에서 로드 시점 스냅샷(undefined 박제) 위험이라 호출 시점 조회로 지연 복원(#4526 계열).
  - `buildRequireRewrites` 는 `require_X()` 그대로(변경 불요).

  ## 범위

  esm·cjs 포맷. **preserve-modules 는 #4524 가 자체 wrapper 기계로 담당**하므로 제외(게이트). **iife/umd/amd(reg_split)는 registry 모델이라 후속.**

  검증: zig 6227/6227 · split-cjs-cross-chunk #4541 가드 esm/cjs × plain/minify 4종(node 실행) · 인접 splitting/preserve-modules 152 pass · effect/zod/three byte-identical.

  Closes #4541

  ## code-review 반영
  - **[r0] cjs 순환 lazy forwarding**: cjs 소비자가 `const{require_X}=require(...)` 로 로드 시점 구조분해하면 CJS↔CJS cross-chunk 순환에서 provider 의 `exports.require_X` 미할당 시점을 스냅샷 → TypeError(#4526 계열). require_X 는 함수라 `const require_X = function(){ return require("...").require_X.apply(this,arguments); }` **호출 시점 조회**로 지연 복원. esm 은 live binding 이라 named import 유지. 순환 가드 추가.
  - **[r1] reset 멱등**: `computeCrossChunkLinks` reset 루프에 새 `wrapper_cross_exports`/`wrapper_cross_imports` clear 추가(재실행/HMR re-link 시 stale export 방지).

- 3400ae1: CSS `url(logo.png)` 처럼 `./` 가 없는 bare 상대 지정자도 자산으로 재작성한다 (#4485).

  CSS 스펙상 `url()` 의 상대 참조는 **스타일시트 자신의 URL** 이 base 다. 그래서 `"logo.png"` 와 `"./logo.png"` 는 같은 파일을 가리켜야 한다. 그런데 지금까지 zntc 는 `./` 가 붙은 것만 재작성하고, bare 형태는 npm 패키지 이름으로 보고 `node_modules` 를 뒤졌다 → resolve 실패 → 경고만 남기고 원문 그대로 방출 → **런타임 404**.

  ```css
  .a {
    background: url(./logo.png);
  } /* → url("./logo-1c4d8b20.png") ✅ */
  .b {
    background: url(logo.png);
  } /* → url(logo.png) ❌ 404 */
  ```

  #4483(worker 지정자)과 같은 루트커즈이며, 같은 처방을 `url()` 에 확장했다. resolve 레이어에서 **기존 해석을 먼저 시도하고, 못 찾았을 때만** `./` 를 붙여 재시도한다.
  - `url(imgpkg/pic.png)` 처럼 지금 `node_modules` 패키지로 해석되던 bare url() 은 **그대로 패키지가 이긴다** (기존 동작 보존 — "패키지 우선 + 상대 폴백").
  - `--platform=node` 에서 `url(path/logo.png)` / `url(url/x.png)` 처럼 첫 세그먼트가 Node 빌트인 이름과 겹치던 자산 디렉토리가 external 로 빠져 원문 방출되던 것도 함께 고쳤다 — CSS 의 `url()` 은 파일 참조지 모듈 지정자가 아니다 (worker 도 동일).
  - scheme 있는 절대 URL(`https:` / `data:` / `blob:`), protocol-relative(`//cdn/x.png`), root-absolute(`/logo.png`), `url(#blur)` 는 그대로 둔다.
  - `?query` / `#fragment` suffix 는 종전처럼 보존된다 (`url(f.eot?#iefix)`).
  - 알려진 한계: `--packages=external` 을 켜면 bare url() 은 여전히 패키지로 간주돼 external 로 빠진다(원문 방출). 이 경우 `url(./logo.png)` 로 쓰면 정상 재작성된다.

- 5886863: `--minify` 의 **dead-store 제거가 살아 있는 대입문을 삭제**하던 무성 오컴파일 수정 (#4503).

  ```js
  let buf = '';
  function flush() {
    out.push(buf);
  } // ← buf 를 클로저로 읽는다
  function emit(t) {
    buf = t; // ← dead 가 아니다. 사이의 flush() 가 읽는다.
    flush();
    buf = '';
  }
  ```

  `buf = t` 가 통째로 삭제됐다. **빌드 exit 0 · 산출물 파싱 통과 · 런타임 에러 0 · 값만 틀림** — 기존 게이트를 전부 통과하는 계열이다. `highlight.js@11` 코어의 `emitMultiClass` 가 정확히 이 패턴이라, 하이라이팅 결과가 `functionfunction f f(a)` 처럼 깨져 나왔다.

  **원인.** DSE 는 두 store 사이에 read 가 있는지를 `Reference` 배열의 위치, 즉 **소스 순서**로 판정한다. 그런데 소스 순서가 실행 순서와 같은 것은 *한 함수의 한 활성화 안에서 straight-line 으로 흐를 때뿐*이다. 이 가정이 깨지는 세 경우를 모두 놓치고 있었다:
  1. **클로저 읽기** — 클로저 안의 read 는 소스 위치가 두 store 밖이라 안 보이지만, 실제로는 사이의 호출 시점에 일어난다.
  2. **재진입** — read/write 가 같은 함수 안이어도 변수가 함수 **밖** 에 선언됐으면 호출이 겹칠 때 바인딩을 공유한다. 사이의 호출이 재귀하거나 `await` 로 인터리빙되면 _다른 활성화_ 가 앞 store 의 값을 읽는다.
  3. **abrupt completion** — `x = 1; if (c) break lbl; x = 2;` 처럼 사이에서 흐름이 끊기면 뒤 store 가 실행되지 않아 앞 store 가 살아남는다.

  **처방.** 판정이 불확실하면 항상 "유지"(보수적)로 간다.
  - read 가 write 와 **다른 실행 단위**(함수/클래스 본문)에 하나라도 있으면 제거 금지.
  - 변수의 **선언 실행 단위 ≠ write 실행 단위** 면 제거 금지 (재진입 차단).
  - 두 store 사이 statement 가 **바깥 흐름을 끊으면** 제거 금지. 단, 그 사이에 _완전히 포함된_ loop/switch 에 묶이는 라벨 없는 `break`/`continue` 와 중첩 함수·메서드의 `return` 은 바깥 흐름과 무관하므로 계속 제거 대상이다.

  진짜 dead store(함수 지역변수를 그 함수 안에서 덮어쓰는, DSE 수익의 대부분)는 그대로 제거된다. 대표 라이브러리 11종 실측 size 영향은 **+11 B / 847 KB (+0.0013%)** 이고, 그 +11 B 는 highlight.js 에서 되살아난 대입문 자체다.

- 51ff984: dead-store 제거가 **평가 부수효과까지 삭제**하던 무성 오컴파일 수정 (#4514).

  ```js
  let x = obj.p; // obj.p 가 getter 면 평가 자체가 부수효과
  x = 2; // 버그: `x = obj.p` 삭제 → getter 미호출

  let y = a.b.c; // a.b 가 undefined 면 TypeError
  y = 2; // 버그: 삭제 → TypeError 안 던짐

  let z = undeclaredGlobal; // ReferenceError
  z = 2; // 버그: 삭제 → 안 던짐
  ```

  근본 원인: dead-store 가 **tree-shaking 용** purity 판정(`purity.isExprPure`)을 썼다. 그건 "이 **선언을 안 만들어도** 되는가" 기준이라 member access 와 미해결 식별자를 pure 로 친다(esbuild 동일). 하지만 dead-store 는 **이미 실행되기로 확정된 표현식을 삭제**하는 패스라, 문 자리 DCE 와 같은 엄격 술어를 써야 한다. 두 패스가 이제 `purity.isRemovableAtStmtPos` 하나를 공유한다.

  함께 수정: 비엄격 함수의 **파라미터** 는 `arguments` 객체와 양방향 aliasing (mapped arguments) 이라 `arguments[0]` 읽기가 참조 배열에 안 잡힌다 — 파라미터 store 는 제거하지 않는다.

  진짜 dead store(부수효과 없는 리터럴·지역 식별자·순수 연산)는 계속 제거된다. 대표 라이브러리 12종 `--minify` 산출물은 **byte-identical**(size 영향 0).

  추가(코드리뷰): 통합한 술어를 **쓰지 않던 두 호출부**가 남아 있었다. `isStmtRemovable(operand)` 은 "이 표현식의 **평가**를 없애도 되는가" 를 답하는데, 강제 변환 연산에서는 operand 의 **값이 관측**된다 — 술어를 잘못된 질문에 쓴 것이다.
  - `rewriteBinaryUnused` 가 `+`/`==`/`<`/`in`/`instanceof` 까지 "양쪽 operand 가 removable 이면 전체 removable" 로 봤다. `({valueOf(){…}}) + 1;` 이 통째로 삭제돼 **valueOf 가 안 불린다**. 강제 변환이 전혀 없는 `===`/`!==` 만 손대도록 좁혔다 (esbuild 도 `1 < foo()` 를 건드리지 않는다).
  - `rewriteObjectUnused` 가 computed key 표현식을 drop 했다. key 는 평가만 되는 게 아니라 그 **값에 ToPropertyKey** 가 걸려 `toString` 이 불린다. computed key 가 있으면 객체를 통째로 유지한다 (esbuild 는 `foo() + ""` 로 강제 변환을 보존한 채 추출한다 — zntc 는 그 합성 대신 보존을 택했다).

  기존 minify 테스트 3건이 이 불건전한 축약을 **박제**하고 있어 함께 갱신했다(node 정본으로 확인 — 셋 다 부수효과가 실제로 호출된다).

- 07eb2ba: `--minify` 시 **구조분해 할당의 shorthand + 기본값** 프로퍼티에서 리네임이 누락돼 런타임에 죽던 버그 수정 (#4493).

  ```
  ReferenceError: stackWeight is not defined
  ```

  `({ position: pos, options: { stack, stackWeight = 1 } } = box)` 가 이렇게 방출됐다.

  ```js
  var t, n, r;
  ({
    position: t,
    options: { stack: n, stackWeight: stackWeight = 1 },
  } = box); // ← value 가 원본 이름
  ```

  `stack`(기본값 없는 shorthand)은 `stack:n` 으로 제대로 확장되는데, `stackWeight`(기본값 있는 shorthand)만 value 위치가 **원본 이름 그대로** 남았다. 결과적으로 미선언 전역에 대입되고(strict ESM → `ReferenceError`), 진짜 지역 변수 `r` 은 영영 대입되지 않는다.

  원인: `({x = 1} = o)` 는 cover grammar 로 `assignment_target_property_identifier`(left=바인딩, right=기본값)가 된다. 이걸 longhand `key:value=default` 로 펼칠 때 **value 위치를 원본 span 으로 복사**해 mangler 리네임과 namespace 치환을 통째로 건너뛰었다. key(프로퍼티 이름)는 원본을 보존하되 value(바인딩)는 치환을 따라가도록 고쳤다.

  선언형(`let {x = 1} = o`)이 아니라 **할당형**(`({x = 1} = o)`)이기만 하면 중첩 여부와 무관하게(최상위 포함) 샜다. `chart.js@4` 의 `buildStacks` 가 정확히 이 패턴을 써서 차트를 렌더할 때 죽었다.

  같은 리네임 누락이 두 곳 더 있어 함께 고쳤다.
  - **es5 다운레벨**: es5 에서는 codegen 이 아니라 transformer 가 구조분해를 풀어낸다. 이때 합성한 대입 타겟 노드에 symbol_id 를 물려주지 않아, 같은 버그가 다른 emit 경로로 재현됐다.
  - **TS namespace**: `namespace N { export let x; ({x = 1} = o); }` 가 `({x:x=1}=o)` 로 방출돼 `N.x` 가 아니라 자유 변수(전역)에 대입됐다 — `--minify` 와 무관하게 값이 조용히 틀리던 표면이다.

  **빌드 exit 0 + 산출물 파싱 통과 + 모듈 평가까지 통과**하고 해당 함수를 **호출할 때만** 터지는 계열이라, 번들을 실제로 실행해 값을 확인하는 스모크 게이트를 함께 추가했다. non-strict 포맷에서는 같은 코드가 조용히 전역을 만들고 지역 변수는 `undefined` 로 남는 **무성 오염**이 된다.

- 20b3d1f: code-split 된 **동적 CJS import** 가 named 멤버를 잃던 무성 오컴파일 수정 (#4522).

  ```js
  // legacy.cjs
  module.exports = {
    foo() {
      return 'FOO';
    },
    bar: 42,
  };

  const m = await import('./legacy.cjs');
  m.foo();
  ```

  |                   | code-split 시 `keys` | `m.foo()`      |
  | ----------------- | -------------------- | -------------- |
  | node (정본)       | `default, foo`       | ✅             |
  | zntc (버그)       | `default`            | ❌ `TypeError` |
  | rolldown / rspack | named 포함           | ✅             |

  **같은 소스가 청킹 설정에 따라 런타임 값이 갈렸다** — 인라인(단일 번들)은 정상, `--splitting` 만 깨졌다. 빌드 exit 0 · 파싱 통과 · 실행만 실패.

  근본 원인: 동적 CJS entry 청크가 CJS↔ESM interop 결과(namespace)를 **`default` 슬롯 하나로 좁혀서** 내보냈다. CJS 는 정적 export 가 없어 named 멤버를 ESM `export` 문법으로 **표현할 수 없으므로** 그대로 유실된다. 같은-청크 경로는 `import()` **호출 자체**를 `__toESM(require_x())` 표현식으로 치환하니 namespace 가 통째로 살아남아서, 두 경로가 갈렸다.

  처방(rolldown 동형): 청크가 **namespace 를 통째로** 실어 보내고(`export default __toESM(require_x())`), 소비자가 `.default` 로 한 겹 벗긴다. esm / cjs / iife·umd·amd 세 형식 모두 동일하게 적용된다. 이제 인라인과 splitting 이 **같은 값**을 만든다.

  함께 수정: 동적 entry 청크의 `__toESM` 헬퍼 주입 조건에서 `can_skip_cjs_default_interop` 예외를 제거했다. 그 예외는 "`default` 값 하나만 내보내던" 시절의 것으로, namespace 를 보내는 지금은 shape 와 무관하게 항상 헬퍼가 필요하다(안 그러면 `ReferenceError: __toESM is not defined`).

  추가(코드리뷰): 첫 수정이 **하드 회귀 4건**을 만들었고 전부 잡았다.
  - 소비자 재작성을 `rewriteImportCallToWrapper`(첫 `indexOf` 1회 + import attributes 미지원)로 바꾼 탓에, **앞선 문자열 리터럴 occurrence** 나 `import("./x.cjs", { with: {} })` 에서 specifier 가 통째로 미치환 → `ERR_MODULE_NOT_FOUND`. #4295 가 고쳤던 바로 그 miscompile 이다. 같은 positional walk 를 쓰되 호출 끝을 **괄호 균형**으로 찾는 재작성기로 다시 썼다.
  - provider 는 `linker orelse break` 로 bail 하는데 consumer 는 `linker` 를 안 봐서, `scopeHoist: false`(linker null)에서 export 가 없는 값을 `.default` 로 벗겨 **TypeError**. provider/consumer/헬퍼 3곳의 복붙 술어를 `dynamicCjsNamespaceEntry` 단일 소스로 합쳤다.
  - federation expose / plugin `emitFile({type:'chunk'})` 도 **같은 dynamic entry 모양**이라 provider 만 바뀌고 그쪽 소비자(container factory / 사용자 코드)는 안 벗긴다 → `default` 슬롯 의미가 조용히 바뀐다. entry 에 `is_import_call` 을 달아 **진짜 `import()` 대상만** namespace 로 가고, 그 둘은 기존 계약을 그대로 유지한다.

- 4cd691e: 인라인되는 dynamic import 의 모듈 방출 순서가 **의존성 역순**이라 TDZ `ReferenceError` 가 나던 버그 수정 (#4520).

  ```
  entry → a → b → barrel → prov       ← 방출 순서 (버그)
  ReferenceError: Cannot access 'second' before initialization
  ```

  정적 import 는 post-order(의존성 먼저)로 방출 순서를 정하는데, **인라인되는 dynamic import 는 그 계산에 참여하지 않고** 발견 순서로 뒤에 붙었다. 그래서 동적 진입점 아래 서브그래프가 통째로 역순이 됐다. splitting 과 무관하게 **단일 번들**에서 재현된다.

  인라인 dynamic import 를 정적 간선과 같은 방출-순서 계산에 넣어 해결. 빌드 exit 0 · 파싱 통과 · **실행만** 실패하는 계열이라 실행 스모크로 가드했다.

- 5a20552: `--target=es2015` / `es2016` 에서 `for await` 를 쓰면 방출된 코드가 **파싱조차 되지 않던** 버그 수정 (#4488).

  ```js
  async function f(xs) {
    for await (const x of xs) use(x);
  }
  ```

  → `function f(xs){ return __async(function*(){ ... await _a.next() ... }); }` — generator 안에 `await` 가 남아 `'await' is not allowed in non-async function`.

  `for await` 다운레벨이 만드는 `await` 노드는 body 를 **방문하는 도중에** 생겨서, 이미 지나간 async lowering 의 방문(`await` → `yield`)을 받지 못했다. `async function` / `async function*` / `async` 화살표 세 경로 모두 해당. async lowering 이 body 를 visit 한 뒤 남은 await 를 정리하는 post-pass 를 추가했다.

- 8f0a320: manualChunks 로 relocate 된 CJS/ESM-wrapped user entry 가 `--splitting` 에서 호출되지 않아 본문이 실행되지 않던 버그 수정 (#4542, #4537 하위케이스).

  ## 증상

  `manualChunks` 로 user entry 모듈을 manual 청크로 relocate 하면 `var require_entry = __commonJS(...)` 선언만 남고 `require_entry();` 호출이 없어 entry 본문 미실행. `node manual-entry-*.js` 무출력.

  ## 루트커즈

  청크 배정(chunk.zig:1163)은 **manualChunks 우선 정책**상 user entry 모듈을 manual 청크에 **의도적으로 그대로 둔다** → 그 manual 청크가 곧 그 entry 의 출력(node 가 실행하는 파일)이다. 그런데 #4537 의 entry-invoke 가 "entry 출력 청크"를 `chunk_is_user_entry`(= `chunk.kind == .entry_point`)라는 **프록시**로 판정한다. relocate 되면 청크 kind 가 `.manual` 이라 이 프록시가 실패 → 호출이 안 나온다. 즉 근본은 "entry 가 어느 청크에 있든 그 청크가 그 entry 의 출력"인데 emit 이 chunk.kind 프록시만 봐 놓친 것.

  ## 수정

  `chunk.kind == .entry_point` 라는 **프록시** 대신 "이 청크가 **프로그램 entry 출력**(node 가 직접 실행)인가" 라는 근본 신호를 쓴다. 기존 `chunk_is_user_entry`(비-dynamic `.entry_point`) 에 relocate 목적지인 `.manual` 을 더한 것이 곧 그 신호 — 분류 규칙을 단일 소스로 재사용한다:

  ```
  const chunk_is_entry_output = chunk_is_user_entry or chunk.kind == .manual;
  ```

  그 출력 청크 안에서 `is_entry_point` 인 모듈(build_flow 가 user/emitted entry 에만 설정, **dynamic-import 대상은 false**)을 호출한다. 이렇게 하면:
  - **relocate 된 entry**(`.manual`) → 호출 ✓ (#4542)
  - **dynamic-import 대상 / plugin `emitFile` on-demand 청크**(dynamic `.entry_point`) → 제외 ✓
  - **common 청크** → 제외 ✓ (user entry 는 애초에 안 남음)
  - **user entry ∧ emitFile'd 동시**(both-case): `addDynamicEntry` 가 "이미 non-dynamic user-entry면 skip" → 단일 비-dynamic `.entry_point` 청크로 남음 → 호출 ✓ (정확히 1회)

  ⚠️ on-demand 여부는 **청크** 단위 사실이라, 모듈 플래그 `is_emitted_chunk_entry` 로 제외하면 both-case(user entry 이면서 emitFile 된 모듈)를 **잘못 뺀다**. 그래서 제외를 청크 kind 로 한다. "entry 를 그것이 든 출력 청크에서 호출"이라는 #4537 규칙을 chunk.kind 무관하게 일반화한 것 — 방어 게이트 없이 근본 신호만 사용. reg_split(bootstrap)·preserve-modules(pm_entry_call) 는 각자 담당하므로 게이트 제외.

  ## 범위 / 후속

  이 PR 은 **esm/cjs 경로만** 일반화한다. `/code-review max` 에서 같은 `chunk_is_user_entry` 프록시가 다른 emit site 에도 쓰임이 드러났고, 각자 별도 기계에 묶여 별도 수정이 필요하므로 형제 이슈로 분리:
  - **#4548 (reg_split)**: iife/umd/amd 의 invoke(1644)+bootstrap(1676) 도 같은 프록시 게이트 — relocate entry 무출력. factory registry(reg_ids)·federation bootstrapSpan 강결합 동반.
  - **#4549 (run_before_main)**: RBM polyfill(477/1021/1093) 도 같은 프록시 — relocate entry 가 polyfill 없이 실행. cross-chunk RBM import·closure 이관 필요. RN/Metro 전용·극드문 조합(#4542 이전엔 entry 미실행이라 가려져 있었음).

  ⚠️ manualChunks 가 user entry 를 다른 entry 의 dep 와 **같은 청크로 묶으면** 그 청크 로드 시 entry 본문이 실행된다("자기 출력 청크에서 호출"의 일관된 결과, #4537 과 동일 성질) — 비정상 config 의 예측 가능한 귀결.

  검증: zig 통과 · manual-chunks #4542 relocate 가드(require_entry() 호출 + node 실행) · 인접 splitting/manualchunks/RN 218 pass. RN fixture 재커밋 금지 준수.

  Closes #4542

- 7d55d86: minify 시 `if (c) ({a} = o)` 를 `c && ({a} = o)` 로 접을 때 **필수 괄호가 사라지던** 버그 수정 (#4481).

  `&&` 는 `=` 보다 우선순위가 높아 `c && {a} = o` 는 `(c && {a}) = o` 로 파싱된다 — `SyntaxError: Invalid left-hand side in assignment`. 빌드는 exit 0 인데 산출물이 파싱조차 되지 않았다 (monaco-editor `ts.worker`, codemirror).

  원인은 `if` → `&&`/`?:` 폴딩 경로가 피연산자를 `emitNode`(= precedence level `.lowest`)로 방출해, 방출 단계의 공통 괄호 로직(`exprNeedsParens`)을 우회한 것이다. 폴딩된 피연산자를 실제 자리의 level(`&&` 의 좌/우, `?:` 의 test/분기)로 방출하도록 바꿔 필요한 괄호가 재유도되게 했다. 같은 뿌리의 아래 케이스도 함께 고쳐진다.
  - `if ((m = f())) g(m)` → `m=f()&&g(m)` (파싱은 되지만 `m = (f() && g(m))` 로 **의미가 바뀌던** silent miscompile) → `(m=f())&&g(m)`
  - `if (c) (a(), b()); else d()` → `c?a(),b():d()` (SyntaxError) → `c?(a(),b()):d()`
  - `if ({}.x) g()` → `{}.x&&g()` (SyntaxError) → `({}).x&&g()`
  - `if ((m = f())) return A; return B;` → `return m=f()?A:B` (의미 변경) → `return (m=f())?A:B`

  아래 두 건은 같은 뿌리(#4042 괄호 투명화)에서 온 것으로 code-review 에서 확인돼 함께 고쳤다.
  - `return ( /* c */ g() )` 가 `return /* c */⏎ g()` 로 방출돼 **ASI 로 undefined 를 반환**하던 버그 (`throw` 는 `Illegal newline after throw`). minify 없이도 발생.
  - `if (let[0]) g()` (sloppy `var let`) 를 `let[0] && g()` 로 접으면 statement 가 `let [` 로 시작해 lexical 선언으로 오파싱 → SyntaxError. 이 경우 폴딩을 포기한다.

- 00b5b66: 방출 단계에서 **단항 연산자 토큰이 병합**되거나 **`**` 좌변 괄호가 사라지던\*\* 버그 수정 (#4482).

  ```js
  f(-(--t)); // 버그: f(---t)        → SyntaxError
  f(-(-t))(
    // 버그: f(--t)         → t 를 감소시키는 silent miscompile
    -a,
  ) **
    b(
      // 버그: -2**2          → SyntaxError
      -a,
    ).toString(); // 버그: -2 .toString() → 문자열 "-2" 가 아니라 숫자 -2 (silent)
  true.toString(); // 버그: !0.toString()  → SyntaxError
  undefined ** 2; // 버그: void 0**2      → SyntaxError
  ```

  원인은 둘이다.
  1. 단항 `-`/`+` 의 **피연산자 슬롯에 토큰 병합 방지 공백 가드가 없었다**. 이항 RHS 슬롯에는 있었지만 단항에는 대응물이 없어 `-` + `--t` 가 `---t` 로 붙었다. minify 와 무관하게 발생한다.
  2. `binaryChildLevels` 가 `**` 좌변의 level 을 올려도, `exprNeedsParens` 에 `numeric_literal`/`boolean_literal` case 가 없어 그 level 이 그냥 버려졌다. 미니파이어가 `-a` 를 `numeric_literal("-2")` 로, `true` 를 `!0` 으로 바꾸는 순간 `.unary_expression` 매칭을 빠져나간다.

  `d3@7` (`d3-ease` 의 elastic) 이 `tpmt(-(--t))` 를 써서 `import * as d3 from "d3"` 를 `--minify` 로 번들하면 산출물이 파싱되지 않았다.

  `/code-review max` 가 같은 계열의 구멍 3건을 더 찾아 함께 고쳤다 (셋 다 `--minify` 없이 번들만 해도 발생).

  ```js
  // flags.js: export const U = undefined; export const ON = true;
  U **
    (2(
      // 버그: void 0**2      → SyntaxError
      ON && -1,
    ) **
      k); // 버그: -1 ** k        → SyntaxError
  x -
    (ON ? -1 : 1) - // 버그: x--1           → SyntaxError
    (ON ? -t : t); // 버그: --t            → t 를 감소시키는 silent miscompile
  ```

  원인은 하나다 — 괄호/공백 판정이 **AST 태그**를 봤는데, codegen 은 emit 시점에 노드를 갈아치운다(상수 인라인, 상수 단락/조건 fold). 그래서 fold 로 사라질 분기를 보고 판단했다.

  처방도 하나다. 토큰 병합 방지를 **출력 바이트 기준**(esbuild `prevOp`/`prevOpEnd`)으로 바꿨다 — 어느 노드가 emit 되든 직전에 나간 바이트를 보므로 fold 와 무관하게 정확하다. AST 룩어헤드(`leadingSignChar`)는 제거했다. `**` 좌변 괄호 판정은 emit 시점의 fold/치환 결정을 그대로 따라 내려가도록 고쳤다.

  덤으로 과잉 공백도 사라졌다: `-(-a - b)` 는 피연산자가 이미 괄호로 감싸이므로 공백이 불필요한데 AST 룩어헤드는 그걸 몰랐다 → 이제 esbuild 와 바이트 동일(`-(-a-b)`).

- 2a926ba: 함수-로컬 `const x` 가 import 참조를 shadow 해 self-TDZ(`const c = c.set(...)`) 나던 것을 **cross-chunk splitting** / **preserve-modules** / **dev-split** 세 토폴로지에서 모두 수정 (#4566, #4563 후속).

  ```js
  // s.js:  const c = new C(); export default c;   // 싱글톤
  // u.js:
  import _c from './s.js';
  export const f = (r) => {
    const c = _c.set(r);
    return c;
  }; // 함수-로컬 c 가 import c 를 shadow
  // 버그: const c = c.set(r) → ReferenceError: Cannot access 'c' before initialization
  ```

  #4563 은 싱글톤과 소비자가 **같은 청크**(target canonical 을 `c$1` 로 rename)인 경우만 고쳤다. 잔여 토폴로지 — (A) cross-chunk splitting(싱글톤이 다른 청크로 hoist), (B) preserve-modules(import 를 문으로 보존, 로컬명이 export 명으로 rename 돼 함수-로컬과 충돌), (C) dev-split(same-chunk 인데 cross-chunk-export 도 돼 lazy override 가 target-rename 을 revert) — 은 target 의 canonical 을 이 청크서 못 건드려 self-TDZ 가 남았다.

  ## 수정

  `resolveNestedShadowForModule` 을 분기: target 이 소비자와 **같은 청크 & cross-chunk-export 아님**이면 target canonical 을 rename(#4563), 아니면(다른 청크 / 파일경계 / cross-chunk-export) target 을 못/안 건드리므로 **소비자의 nested(scope 1+) 바인딩**을 rename. 소비자 로컬은 토폴로지 무관하게 항상 rename 가능하므로 세 케이스를 통합 해소한다.

  ### `/code-review max` 반영
  - **참조 이름은 same-chunk 면 canonical local, cross-chunk 면 전역 공개명**: same-chunk 소비자는 로컬명으로 참조하므로 전역명으로 shadow 를 찾으면(local!=global) 놓쳐 #4563 이 회귀. `target_same_chunk` 판정 후 ref_name 결정.
  - **eval/`with` 가드**: consumer-rename 는 `resolveWrapperConsumerShadows` 와 동일하게 `blocksMangling()` 모듈 skip(동적 이름 참조 → 리네임 시 ReferenceError). minify 도 skip(mangler 담당).
  - **공유 헬퍼 `renameConsumerScopeBindings`**: consumer-nested-rename 루프를 `deconflictConsumerShadows`(#4533)와 공유 — 드리프트 제거(가드/scope 처리 단일 출처).
  - 회귀 가드 cross-chunk 구조 검증에 `fChunk` 정의 확인 추가(undefined 시 vacuous 통과 방지).

  ## 검증
  - (A) cross-chunk splitting: `import { c }` + `const c$1 = c.set(...)`, 실행 `f:6 / 6`.
  - (B) preserve-modules: `import { default as c }` + `const c$1 = c.set(...)`, 실행 `f:6`.
  - (#4563) same-chunk(non-cross-export): `channels$1`(target rename) 유지, `rgba:10`.
  - 실제 mermaid: minify·non-minify **양쪽 9종 다이어그램 브라우저 렌더 성공**.
  - 회귀 가드: `split-runtime-smoke.test.ts` `#4566(A)`/`#4566(B)`. zig 전체 + 통합(4272) 무회귀 — per-chunk 리네이머는 모든 splitting/preserve-modules 빌드 코어라 전량 검증.

- b99caca: `new` callee 파싱이 member 체인 / tagged template 을 흡수하지 못해 **진단 없이 잘못된 코드를 방출**하던 버그 3건 수정 (#4500).

  ```js
  new new Inner().C(); // 방출: new new Inner()().C()  → TypeError: (intermediate value) is not a constructor
  new tag`x`.B(); // 방출: new tag()`x`.B()       → TypeError: (intermediate value) is not a function
  ```

  ECMAScript 는 `MemberExpression: new MemberExpression Arguments` 이므로 중첩 `new` 뒤의 `.C`/`[k]` 와 callee 안의 `` `tpl` `` 은 **바깥 new 의 callee** 에 속한다(`new (new Inner().C)()`). 그런데 `parseNewCallee` 가 중첩 new 를 만들고 **즉시 return** 해서 뒤의 member 체인 루프에 도달하지 못했고, 그 루프엔 tagged template arm 자체가 없었다. 그 결과 체인이 바깥 new *밖*으로 새어나가고, argless 로 끝난 바깥 new 에 codegen 이 `()` 를 다시 붙여 원본과 다른 프로그램이 됐다.

  파이프라인 **idempotency** 도 함께 깨져 있었다 — zntc 가 `new (new A().b)()` 를 `new new A().b()` 로 방출하고, 그 출력을 zntc 가 다시 읽으면 `new new A()()` + `.b()` 로 잘못 재해석했다(2-pass/번들 시 위험).

  세 번째로, TS 타입 래퍼가 argless-new head 를 가려 SyntaxError 를 놓치던 accept-invalid 도 고쳤다 — `new a\`x\`!?.b`는 타입 소거 후`new a\`x\`?.b`와 같은 SyntaxError 인데`!`/`as T`/`<T>x`래퍼를 walk 가 안 넘어가 exit 0 으로 수용했다(ZNTC0623 정상 발생). Flow 의`(x: T)`cast 는 **괄호 자체**라 통과시키면 안 된다(유효한`(new a: any)?.b`오거부) —`isParenFreeTypeWrapper` 로 분리했다.

  "tagged template 이 new 의 callee" 라는 AST 모양이 처음 생기면서 그 모양을 못 다루던 하류 3곳도 함께 고쳤다:
  - **codegen**: callee 안의 call 에 괄호를 안 붙여 `` new (f())`x` `` → ``new f()`x`()`` (f 가 *생성*되고 template 결과가 *호출*됨). member 의 object 처럼 tagged template 의 tag 에도 `forbid_call` 을 전파.
  - **es5/es2015 다운레벨**: `lowerSpreadNew` 가 callee 를 identifier 로 가정해 `new a.b(...args)` 가 **컴파일러 crash** 였다(기존 버그). temp 캡처로 callee 를 1회만 평가하도록 수정 — `new ((_a = a.b).bind.apply(_a, ...))()` (tsc 동형).
  - **minify**: `` (0, o.tag)`x` `` 의 sequence 를 풀어 tag 가 `this=o` 로 호출되던 것 방지.

- 4cd691e: TS 접미사(`!` non-null / `<T>` 타입인자)가 `new` 의 callee **밖으로 새던** 무성 오컴파일 수정 (#4505).

  ```ts
  const b = new tag<number>`${'hello'} ${'world'}`(100, 200);
  // 방출(버그): new tag()`${"hello"} ${"world"}`(100, 200)
  //             → tag 를 *생성*한 뒤 그 인스턴스를 태그 호출 (완전히 다른 프로그램)
  // 방출(정상): new tag`${"hello"} ${"world"}`(100, 200)   ← tsc 동일
  ```

  ECMAScript 문법상 `MemberExpression TemplateLiteral` 은 그 자체가 MemberExpression 이라 tagged template 은 **바깥 new 의 callee** 에 속한다. 그런데 `parseNewCallee` 가 member 체인 루프를 **다 돈 뒤에** TS 접미사를 처리해서, 타입인자가 붙는 순간 callee 가 거기서 끊기고 뒤따르는 template 이 new 밖으로 새어나갔다. argless 로 끝난 바깥 new 에 codegen 이 `()` 를 다시 붙여 `new tag()` 가 됐다.

  타입인자 speculation 을 member 루프 **안으로** 옮겨 해결. #4500(같은 함수의 `kw_new` 분기가 즉시 return) 과 같은 파일, 다른 루트커즈다.

  TSC 컨퍼먼스 스냅샷(`taggedTemplatesWithTypeArguments2`)이 이 오컴파일을 **박제**하고 있어 함께 갱신했다 — 갱신 후 tsc 정본 emit 과 일치한다.

- 6222bf2: `new a?.b\`x\`?.c`처럼 argless`new`의 optional callee 와 trailing`?.` 가 겹칠 때 진단 ZNTC0623 이 **2번** 발행되던 문제 수정 (#4048).

  두 검사 지점이 **같은 `new`** 를 각각 보고하고 있었다. 복구 경로가 callee 의 `?.` 를 비-optional 멤버로 소비해 버려서, AST 에 "이 new 의 callee 는 optional 이었다" 는 사실이 남지 않았던 게 원인이다. dedup 필터로 뭉개는 대신 그 사실을 `new` 노드에 비트로 복원해, 뒤따르는 검사가 같은 new 를 다시 보고하지 않게 했다.

  **같은 new 안에서만** 접는다 — 서로 다른 `new` 두 개는 각자의 위반이므로 그대로 2건이 나온다 (`new new a?.b\`x\`?.c`, `new (new a?.b)\`x\`?.c`). 다른 진단(ZNTC0607 tagged template on optional chain)도 억제되지 않는다.

- 77409b1: `manualChunks` 가 user entry 모듈을 manual 청크로 **relocate 하지 않도록** 변경 — user entry 는 항상 자기 entry_point 청크에 유지된다(rollup/esbuild 불변식). `--splitting` + `manualChunks` 로 entry 를 옮기면 실행이 깨지던 버그 계열(#4542/#4548/#4549/#4551)을 **근본 원인**에서 제거.

  ## 배경 — 왜 화수분이었나

  예전엔 `manualChunks` 패턴이 entry 를 매칭하면 그 entry **모듈 자체**를 manual 청크 안에 넣었다(chunk.zig 의 "manual 우선" 정책). 그런데 emit 파이프라인의 **십수 개 site** 가 "user entry 는 자기 `.entry_point` 청크에 산다"는 불변식(`chunk_is_user_entry` / `entry_mod_idx`)에 의존한다: 표준 entry-invoke, reg_split bootstrap·보편 wrapper, `"use client"` directive 호이스팅, `run_before_main` polyfill, dev HMR runtime, dev_split 선-init… entry 를 옮기면 이 전제를 쓰는 모든 곳이 하나씩 깨졌고, 파이프라인 전역에 흩어져 있어 **고칠수록 다른 코너에서 새 버그가 나왔다**(리뷰 라운드마다 서로 다른 서브시스템). rollup/esbuild 는 애초에 entry 를 relocate 하지 않아 이 버그 클래스가 존재하지 않는다.

  ## 수정 — entry 는 옮기지 않는다

  chunk.zig 의 manual 청크 배정에서 **user(비-dynamic) entry 를 제외**한다 — dynamic import 대상(#1848/#1849)이 이미 제외되는 것과 정확히 같은 방식:
  - **manual seed 수집**(resolver·record 경로): user entry 는 seed 로 안 넣는다. resolver 함수는 **여전히 호출**해 `getModuleInfo` 등 inspection hook 부작용은 보존하되, entry 의 배정 결과만 무시한다.
  - **Phase 2.5 BFS 전파**: user entry 에는 manual bit 를 안 세운다(vendor seed 의 transitive dep 로 도달해도 차단, entry 를 통한 dep 전파도 중단).
  - **Phase 4 강제 이동**: user entry 는 위 seed/전파에서 manual bit 를 못 받으므로 애초에 manual 청크에 배정되지 않는다 → Phase 4 에서 자기 entry_point 청크로 이동. (Phase 4 의 "manual 이면 그대로 유지" 예외는 **유지** — 이제 그건 dynamic import 대상이 manual seed 의 static dep 로 전파돼 흡수된 경우만 보호. 그걸 도로 빼내면 cross-chunk ReferenceError.)
  - **warn**: `manualChunks` 가 entry 를 매칭하면 "entry 는 relocate 되지 않고 자기 청크에 유지됩니다" 경고(rollup 관례).

  matched 된 **non-entry** 모듈은 종전대로 manual 청크로 간다. entry 만 매칭한 manual 청크는 비어서 생성되지 않는다.

  ## 효과
  - `--format esm|cjs|iife|umd|amd --splitting` + `manualChunks` 가 entry 를 매칭해도 entry 는 표준 경로로 정상 실행(무출력/SyntaxError 없음).
  - #4542(esm/cjs relocate 미실행), #4548(reg_split relocate 미실행), #4549(RBM 미emit), #4551(umd export 값) 이 **전부 해소** — entry 가 안 움직이니 인프라가 흩어질 일이 없다. #4552(reg_split RBM cross-chunk ESM import)는 relocate 와 무관한 pre-existing 이라 별도.
  - #4542 가 도입했던 emit-side 일반화(`chunk_is_entry_output` +manual 스캔)는 이제 불필요 → `chunk_is_user_entry` 로 원복(both-case 처리 위한 is_entry_point 스캔만 유지).

  ## 참조 번들러

  rollup/esbuild 모두 `manualChunks`/`splitting` 에서 entry 모듈을 relocate 하지 않는다(entry 는 항상 자기 출력 파일). 이 변경으로 zntc 도 동일 불변식을 따른다.

  검증: zig test(chunk_test #4553 유닛 가드 + 전체) · manual-chunks/splitting/reg_split/MF integration · esm/cjs/iife/umd/amd × (entry-only 매칭 / entry+vendor 매칭) `node` 실행 · 통합 4255 pass.

  (#4542 는 PR #4550 으로 이미 close — 이 변경은 그 emit-side 접근을 원복하고 근본을 chunk.zig 로 옮긴다.)

  Closes #4553
  Closes #4548
  Closes #4549
  Closes #4551

- 53ab25e: 코드 스플리팅 + `--minify` 에서 **materialize 된 namespace 객체의 getter** 가 같은 청크 소비자에게도 크로스-청크 전역 공개명을 써서 런타임에 죽던 버그 수정 (#4502, #4492 의 네 번째 표면).

  ```
  ReferenceError: second is not defined
  ```

  `import * as ns` 를 **값으로** 쓰면(`const o = ns`) 정적 멤버 재작성이 불가능해 객체가 materialize 된다. 그 리터럴은 **정의자 청크** preamble 로 들어가는데, getter 본문이 크로스-청크 전역 공개명을 쓰고 있었다:

  ```js
  // 공유 청크 — 선언은 여기 있다
  let n = { label: 'second' },
    r = { label: 'other' };
  var ns_ns = {
    get second() {
      return second;
    },
    get other() {
      return r;
    },
  };
  //                          ^^^^^^ 이 청크엔 `second` 선언이 없다 → ReferenceError
  ```

  `other` 는 크로스-청크로 안 나가서 chunk-local `r` 을 올바르게 쓰는데, `second` 는 **다른 청크가 소비해서 전역 공개명이 등록됐다는 이유만으로** 그 이름을 썼다.

  **왜 순진한 게이트로는 못 고치는가.** getter 생성 지점(`buildInlineObjectStr`)을 "같은 청크면 로컬 이름" 으로 게이트하면 #4101 이 회귀한다. 그 시점엔 **per-chunk rename 이 아직 안 돌아서** 로컬 이름이 미-deconflict 원본 이름이기 때문이다 — 서로 다른 모듈의 동명 `const k` 두 개가 한 청크에서 `k` / `k$1` 로 갈려야 하는데 둘 다 `k` 로 collapse 된다(`e1 XK YK XK YK` → `e1 XK YK XK XK`). 코드가 전역 공개명을 쓰고 있던 건 그것이 **"확정된 이름의 대리물"** 이었기 때문이다.

  **처방은 게이트가 아니라 타이밍.** 공유 ns preamble 생성을 청크 emit 루프의 `computeRenamesForModules` **뒤** 로 옮겨(출력 위치는 `insertSlice` 로 종전과 동일하게 유지) chunk-local 이름이 확정된 뒤에 리터럴을 만든다. 그러면 getter 가 (같은 청크 선언 → 확정된 chunk-local 이름 / 다른 청크 선언 → 크로스-청크 전역 공개명) 을 정확히 고른다. `ns_inline_cache` 도 소비자 청크마다 문자열이 달라지므로 `(emitter 청크, target)` 복합 키로 re-key 했다.

  빌드 exit 0 + 산출물 파싱 통과 + **실행만 실패**하는 계열이라, 번들을 실제로 실행하는 스모크 테스트를 함께 추가했다.

- 4cd691e: 깊게 중첩된 **Flow 타입**과 **식**에서 재귀-하강 파서가 스택 오버플로우(SIGSEGV)로 죽던 것 수정 (#4518, #4519).

  ```js
  ((((( ... 10000 ... 1 ... )))))     // 식
  type T = ((((( ... A ... )))));     // Flow 타입
  ```

  #4146 이 TS 타입 파서에 깊이 가드를 넣었지만 **Flow 타입 파서**와 **식 파서**에는 없었다. 중첩 식/타입은 진짜 트리라 재귀 자체를 없앨 수는 없고, 처방은 참조 구현들과 동일하게 **크래시 → 진단**이다 (esbuild `Expression too deeply nested`, tsc TS1128, oxc 동일).

  식 쪽에 새 진단 `ZNTC0920 expr_too_deeply_nested` 를 추가했다. 정상 코드가 닿을 수 없는 깊이에서만 발동한다.

- d5f026b: 깊게 중첩된 **TypeScript 타입 구문**에서 파서가 스택 오버플로우(SIGSEGV)로 죽던 버그 수정 (#4146).
  (Flow 타입 파서 `flow.zig` 는 독립 구현이라 같은 계열의 크래시가 남아 있다 — 별도 이슈로 추적.)

  ```ts
  type X = /* … 수천 겹 … */ T; // 그 전엔 프로세스가 SIGSEGV (exit 134)
  ```

  타입 파서는 상호재귀 하강(`parseType` → 유니온 → … → primary → 괄호/조건부/함수/제네릭/튜플/객체 → 다시 `parseType`)이라 **중첩 1단계마다 파서 스택이 한 겹씩** 쌓인다. 배열 postfix(`T[]`, 반복 루프)나 유니온(flat list)과 달리 이 형태들은 바깥 노드가 안쪽 타입 전체를 자식으로 갖는 진짜 트리라 단일 루프로 평탄화되지 않는다.

  이제 타입 중첩 깊이 상한(256)을 두고, 초과 시 크래시 대신 **`ZNTC0919` 진단 1건**으로 우아하게 실패한다. 상한은 양쪽에서 실측해 잡았다 — 실제 코드(node_modules + 저장소 소스 94,403 파일)의 타입 중첩은 32 단계에도 못 미치고, 안전 쪽으로는 1MB 급 스레드 스택에서도 여유가 있다. 정상 코드의 파싱 결과는 바뀌지 않는다(실파일 3,000개 출력 바이트 동일 확인).

  덤으로 `a < a < a < …` 같은 **유효한 비교 연산 체인**이 수천 항에서 죽던 크래시도 함께 사라진다 — 식 파서가 `ident <` 를 타입 인자로 speculative 파싱하며 같은 재귀를 타던 경로였다.

- 7ad3022: `**` 좌변 괄호 계약을 **사후조건으로 강제** (#4482 후속).

  `binaryChildLevels` 는 "괄호가 필요하다" 를 자식 level 을 올리는 것으로 표현하는데, 실제 괄호를 치는 쪽(`exprNeedsParens`)이 그 노드 종류를 모르면 **level 이 그냥 버려진다** — 이게 `-2**2` / `void 0**2` 가 방출되던 정확한 기전이었다. 두 목록이 어긋나도 아무도 안 잡아줬다.

  이제 `**` 좌변이 prefix 단항으로 시작한다고 판정했는데 방출된 첫 바이트가 `(` 가 아니면 runtime_safety 빌드(테스트·CI)에서 즉시 panic 한다. 이 사후조건이 켜지자마자 남아 있던 불일치를 하나 더 찾았다 — `powLeftNeedsParen` 이 **모든** numeric literal 에 true 를 반환하는데 `exprNeedsParens` 는 **음수만** 괄호를 쳐서, 양수 리터럴(`2**3`)은 level 만 올라가고 wrap 은 안 걸리고 있었다 (동작은 우연히 맞았다). 양쪽을 정확히 맞췄다.

- 6c292a3: `--preserve-modules`(ESM 출력)에서 **익명 `export default class {}` / `function(){}`** 를 낸 모듈이 ESM-wrap 되면 `SyntaxError: Export '_default' is not defined` 로 모듈이 로드되지 않던 것 수정 (#4573).

  ```js
  // b.js:  export default class { greet(){ return "hi"; } }
  // a.cjs: module.exports = require("./b.js");   // b 를 ESM-wrap 강제
  // entry: import D from "./b.js"; import "./a.cjs"; console.log(new D().greet());
  ```

  ## 근본 원인

  ESM-wrap lowering(`esm_wrap.zig`)은 export 를 `__esm(() => {…})` 클로저 밖 top-level 로 hoist 한다(`var X;` 선언 + 클로저 안 `X = …` 할당). `.class_declaration` 분기는 **클래스 이름이 있을 때만** 그 이름을 hoist 했다. 익명 default class 는 이름이 없어 synthetic `_default` 의 `var _default;` 가 hoist 되지 않았고, codegen 은 클로저 안에서 `_default = class {…}` 로 할당 + top-level `export { _default }` 를 방출 → 미선언 참조.

  value/arrow default(`export default expr` / `() => …`)는 `effective_tag` 가 선언이 아니라 `else` 분기가 이미 `_default` 를 hoist 했고, named class·function, 익명 function 도 정상이었다.

  ## 수정

  익명이고 `export default` 면 `default_export_name`(`_default`)을 hoist 한다:
  - `.class_declaration` 분기(`class_name_idx.isNone()`) — 익명 default class.
  - `.function_declaration` strict_execution_order 분기(`fn_name_idx.isNone()`) — 익명 default function. `/code-review max` 적발: RN 프리셋(strict)에서 codegen 이 `_default = function(){}` 로 할당해 class 와 동일 버그. 5곳으로 중복돼 있던 default 이름 파생을 `defaultExportName` 헬퍼로 통합.

  ## 검증
  - 회귀 스위트 `preserve-modules-default-export.test.ts`: default 형태(익명 class/function/arrow/extends, named class/function, value) × esm/cjs × plain/minify + **익명 function RN(strict)** — 전부 통과(익명 class ESM·익명 function RN 이 수정 전 실패).
  - 방출: `var _default;` top-level 선언 + 클로저 안 `_default = class {…}`/`_default = function(){}` + `export { _default }` 일관.
  - zig 전체 test, 통합 스위트 무회귀.

  ## 별개 잔여 (이 PR 범위 밖)
  - **RN downlevel class 헬퍼 중복**(#4574): `--preserve-modules --platform=react-native` 에서 class 를 export 하면 다운레벨 헬퍼(`__classCallCheck`/`__extends`)가 import + hoisted var 로 이중 선언 → SyntaxError. 익명·named·default 무관(class 다운레벨 특정).

  Refs #4573

- cb58f6f: `--preserve-modules --format=cjs` 순환 import 에서 **function 선언 export** 가 소비자 로드 중 `undefined` 로 잡혀 `TypeError` 나던 것 수정 (#4532 증상4).

  ```js
  // e1.js: import { b } from "./e2.js"; export function a(){ return "A"; }
  // e2.js: import { a } from "./e1.js"; export function b(){}  a();  // ← 로드 중 e1.a() 호출
  ```

  ## 근본

  cjs 는 `exports.a = a` 를 모듈 본문 **끝**(require 뒤)에 방출한다. 순환에서 e2 가 e1 을 require 하는 시점엔 e1 의 `exports.a = a` 가 아직 실행 전 → e2 의 `require("./e1.js").a` = undefined. ESM 은 function 선언이 hoisting 돼 live-binding 으로 항상 함수(`typeof a === "function"`). esm 출력은 정상이라 **cjs 전용**.

  ## 수정

  unwrapped preserve-modules cjs 모듈의 **named function 선언 export** 를 `exports.<fn> = <local>;` 로 require 블록 **앞**에 hoist(function 은 스코프 상단으로 hoisting 되므로 참조 가능) + bottom 방출에서 제외(중복 방지).
  - 판정 `exportBindingIsHoistableFn`: 직접 `.local` 선언 + semantic `decl_flags.is_function`. re-export 는 소스가 자기 것 hoist 하므로 제외. default 는 `module.exports`/`exports.default` 모드 로직과 충돌해 제외.
  - 삽입은 `computeRenamesForModules` 후(리네임명 확정), `ns_preamble` insert 앞(위치 shift 방지). `ns_preamble_pos`/insertSlice 선례를 따름.
  - bottom 제외는 `emitCjsEntryExports` 에 hoisted-이름 집합 전달(같은 predicate 공유 → 발산 없음).
  - live getter(#4532 증상3 서 엣지 다수로 드롭)를 피하고 값 hoist 로 처리.

  ## 검증
  - 회귀 스위트 `preserve-modules-cjs-circular-fn.test.ts` 6종: 다중-entry 순환 function 호출(esm/cjs × plain/minify)·default 병존 named 순환·non-circular(hoist 무해).
  - preserve-modules 189·cross-chunk/splitting/wrapper 186 통합 + zig 전체 무회귀.

  ## `/code-review max` 반영
  - **[0]** hoist 게이트가 `output_exports` 를 안 봐 `--output-exports=none`/`default_` 에서도 `exports.fn=fn` 이 새던 것 → `.auto`/`.named` 로 게이트(hoist·skip 양쪽).
  - **[1][2]** `exports.X=X` 방출을 `appendCjsExportBinding(live=false, min=false)` 재사용으로 단일화 — 같은-파일 bottom(emitCjsEntryExports, minify 무시 `=`/`;\n`)과 형식 일치.

  ## 한계 (별개, 이 fix 범위 밖)
  - **소비자 자신의 import 가 TDZ**: 순환 중 paused 모듈의 `const { b } = require(...)` 는 아직 미초기화라, 그 모듈의 함수가 자기 import 를 참조하면 TDZ. 소비자-측 lazy 참조 필요(별개 층).
  - **const/let/class export** 는 hoisting 불가·ESM 도 순환서 TDZ 라 대상 아님.
  - **default 의 순환 접근** 은 `module.exports` bind-whole + partial 로 별개.

- 7242aa5: `--preserve-modules` + `--format=cjs` 에서 **CJS↔CJS 순환**이 로드 시 `TypeError` 로 죽던 것 수정 (#4526).

  ```js
  // a.cjs
  const b = require('./b.cjs');
  exports.a = function a() {
    return 'A+' + b.b();
  };
  // b.cjs
  const a = require('./a.cjs');
  exports.b = function b() {
    return 'B';
  };
  ```

  node 정본은 `A+B` (require 가 lazy 라 순환 정상 처리). `--format=esm` 도 정상. `--format=cjs` 만 `TypeError: require_a is not a function`.

  근본 원인: cjs 소비자가 래퍼 심볼을 **구조분해**했다.

  ```js
  const { require_b } = require('./b.js'); // ← 로드 시점에 값을 **복사**
  ```

  순환에서 b.js 가 **아직 평가 중인** a.js 를 require 하면 `exports.require_a` 가 미할당이라 **undefined 를 박제**한다. ESM 은 live binding 이라 나중에 할당된 값을 보고, node 자신은 `require()` 가 partial exports **객체**를 돌려주고 그걸 참조로 들고 있으므로 무사하다 — 구조분해가 그 지연을 깨뜨린다.

  처방: 래퍼 심볼(`require_X` / `init_X`)은 **함수**라 호출 시점에 조회하도록 lazy forwarding 으로 바인딩한다.

  ```js
  require('./b.js'); // side-effect: 실행/등록 순서 보장
  const require_b = function () {
    return require('./b.js').require_b.apply(this, arguments);
  };
  ```

  실제 호출은 모듈이 완전히 평가된 뒤에 일어나므로(`entry` → `require_a()` → a 본문 → `require_b()` → …) 그때는 provider 의 `exports.require_X` 가 이미 채워져 있다.

  ⚠️ **holder 변수(`const __zntc_w0 = require(...)`)를 두면 안 된다.** 우리가 이름을 지어 top-level 에 깔면 그 이름은 deconflict 를 안 거쳐서 사용자 코드의 동명 top-level 심볼과 **중복 선언**(`SyntaxError: Identifier '__zntc_w0' has already been declared`)이 난다. `require()` 는 node 가 memoize 하므로 forwarding 안에서 다시 불러도 싸다 — holder 자체가 불필요하다.

  추가(코드리뷰): **`exports_X` 도 lazy 여야 한다.** 첫 수정은 함수형 래퍼(`require_X`/`init_X`)만 lazy 로 만들고 `exports_X`(ESM-wrap dep 의 exports 객체)는 eager 복사로 남겼다. 그러면 순환에서 dep 이 **아직 평가 중**일 때 provider 의 `exports.exports_X = …` 가 아직 안 깔려 **undefined 를 박제**하고, 나중에 `__toCommonJS(undefined)` → `TypeError: Cannot convert undefined or null to object` 로 죽는다 — **#4526 이 고치려던 바로 그 결함이 절반만 고쳐진** 것이다.

  `exports_X` 는 객체라 forwarding 으로 감쌀 수 없지만, 소비자의 사용처가 **항상** `(init_X(), __toCommonJS(exports_X))` — `init_X()` 가 먼저 평가되는 순차식이다. 그래서 `let` 으로 선언하고 **init forwarding 안에서 갱신**한다.

- 45a783c: `--preserve-modules --format=cjs` 에서 **default-only 모듈**(default export 만) 을 default import 하면 `TypeError: X is not a function` 로 실패하던 것 수정 (#4580).

  ```js
  // m1.js: export default function foo(){ return "D1"; }
  // entry: import a from "./m1.js"; console.log(a());
  ```

  ## 근본

  default-only 모듈은 `module.exports = X`(default = exports **전체**) 로 방출된다(named 이 섞이면 `exports.default = X` + `__esModule`). 그런데 소비자 import 블록(chunks.zig)은 **항상** `const { default: foo } = require("./m1.js")` 로 `.default` 를 구조분해했다 — `module.exports = foo` 는 `.default` 가 없으니 `foo`=undefined → TypeError. ESM 출력은 Node 네이티브 interop 으로 정상이라 **cjs 전용**.

  ## 수정

  소비자가 dep 이 **default-only**(→ provider 가 `module.exports = X` 방출) 이고 default 단일 import 면, `require()` 결과 **전체**를 바인딩한다: `const foo = require("./m1.js")`. rollup/esbuild 의 런타임 interop 헬퍼(`getDefaultExportFromCjs`/`__toESM`) 대신, preserve-modules 는 provider shape 를 정적으로 알 수 있어 헬퍼 없이 형태를 맞춘다(더 깨끗).
  - default-only 판정 `cjsDepDefaultOnly`: dep 청크 모듈에 default 있고 named 없음. `export *`(ESM 스펙상 default 제외, named 확장) 는 **소스로 재귀 flatten**(`moduleHasAnyNamedExport`)해 provider 의 `collectExportsRecursive` 와 판정을 맞춘다 — star 가 named 0 개면 provider 는 `module.exports = X` 이므로 소비자도 전체 바인딩해야 한다. 미해결/external star 는 보수적으로 구조분해.
  - `.auto`/`.default_` OutputExports 게이트(`.named` 은 `exports.default` 라 구조분해가 맞음). dep 이 완전 unwrapped(래퍼 경로 아님)일 때만.
  - deconflict/전역명/lazy 로컬 처리는 심볼 블록과 동일 경로 재사용(#4576 `mintConsumerLocal`).

  ## 검증
  - 회귀 스위트 `preserve-modules-cjs-default-interop.test.ts` 6종: default-only(전체 바인딩)·default+named(구조분해 유지)·re-export 배럴·mixed 배럴·**동명 default 2개(#4576 deconflict + #4580 interop 협업 → 실행 `12`)**·named-only(무영향).
  - #4576 cjs 동명 default 테스트를 emit-only → **런타임 검증**으로 승격(이 fix 로 실제 실행됨).
  - preserve-modules 171·cross-chunk/splitting/wrapper 137 통합 + zig 전체 무회귀.

  ## `/code-review max` 반영
  - **[0]** `cjsDepDefaultOnly` 가 `export *` 를 무조건 named 로 봐, provider 가 star flatten 후 named 0 → `module.exports = X` 인데 소비자는 구조분해 → TypeError 잔존(재현). → star 를 재귀 flatten(`moduleHasAnyNamedExport`)해 provider 와 일치.
  - **[2]** bind_whole 의 dead `lazy_local_keys`(pm_cjs 라 항상 false) 제거 + 불필요한 `if (preserve_modules)` 가드 제거.
  - **[1]** symbol-level·bind_whole 의 로컬 발급+정합 로직을 `deconflictedConsumerLocal` 헬퍼로 통합(정책 발산 방지).

  ## 한계
  - `--minify-identifiers`(따라서 `--minify`)는 별개 선행 mangler 버그(#4579 계열)로 소비자 default import 로컬과 body 참조가 발산해 실패한다 — 이 fix·구조분해/전체바인딩 무관하며 main 도 동일(단일 default 포함 광범위). #4579 에서 처리.

- 33fcbb0: `--preserve-modules`(CJS/ESM)에서 **소비자가 re-export 배럴 경유로 ESM-wrap dep 을 import** 하면 `undefined` 를 잡아 `TypeError: X is not a function` 나던 것 수정 (#4532 증상3).

  ```js
  // b.js:  export const CONST = 42; export function fn(){ return "F"; }
  // a.cjs: module.exports = require("./b.js");   // b 를 ESM-wrap 강제
  // r.js:  export { CONST, fn } from "./b.js";   // re-export 배럴
  // entry: import { CONST, fn } from "./r.js"; import "./a.cjs"; console.log(CONST + "|" + fn());
  // 버그(CJS/minify): TypeError: fn is not a function
  ```

  ## 근본 원인

  ESM 소비자가 배럴 경유로 import 하면 re-export 체인이 wrap dep(b.js)로 직접 해석돼, 소비자 preamble 이 forwarding 썽크(`let X; const init_X = ...`)의 `init_X()` 를 호출해야 X 가 채워진다("소비자는 심볼을 쓰기 전 init_X() 를 부른다"는 계약). 그런데 init 주입 게이트가 **직접 import 대상**(`canonical_m_opt` = 배럴, non-wrap)만 봐서 막혀 `init_X()` 를 안 깔았다 → 소비자가 undefined X 를 참조.

  ## 수정

  소비자 init 주입에서, 직접 대상이 non-wrap 이어도 **`resolved.canonical`(re-export 체인 끝)이 ESM-wrap 이면 그 wrap dep 의 `init_X()` 를 소비자 preamble 에 주입**한다. `esm_init_set` 로 중복 방지, tree-shake 가드 유지.

  `/code-review max` 반영:
  - **preserve-modules 한정**: 각 모듈이 별도 파일이라 forwarding 썽크(init_X)가 소비자 파일에 로컬 정의된다. splitting 은 init_X 가 cross-chunk 라 이 청크서 undefined 일 수 있어(그쪽은 cross-chunk 네이밍이 별도 처리) 제외.

  ## 검증
  - CJS/ESM × plain/minify **전부** `42|F` (수정 전 CJS/minify 는 `TypeError`).
  - splitting(비-preserve-modules)은 게이트로 미적용 — 자체 경로로 정상(`42|F`), 무회귀.
  - 회귀 가드: `preserve-modules-cjs.test.ts` 에 증상3 실행 가드(node 실제 실행).
  - zig 전체 test + 통합 스위트 무회귀.

  ## 잔여 (#4532 epic)
  - 배럴 **자체** exports 를 CJS 로 직접 `require("./r.js").X` 하는 경로는 별도(live getter 필요 — `__export`/minify 이름·default·wrapped 포맷·accessor 시맨틱 엣지 다수라 별도 설계). 증상 1(동명 붕괴 `BB`) CJS, 증상 4(순환) 도 별개 근본. 후속.

- c06a4e9: `--preserve-modules`(CJS)에서 **서로 다른 wrap dep 이 동명 export 를 내고 한 소비자가 둘 다 import** 하면, 소비자 본문이 한 이름으로 붕괴해 잘못된 값을 조용히 방출하던 것 수정 (#4532 증상1).

  ```js
  // b.js:    export function tag(){ return "B"; }
  // c.js:    export function tag(){ return "C"; }
  // a.cjs:   module.exports = require("./b.js"); require("./c.js");   // b·c 를 ESM-wrap 강제
  // entry:   import { tag } from "./b.js"; import { tag as tag2 } from "./c.js"; import "./a.cjs";
  //          console.log(tag() + tag2());
  // node canonical: "BC"
  // 버그(CJS): "BB"  ← console.log(tag() + tag()) 로 붕괴 (에러 없는 조용한 오컴파일)
  ```

  ## 근본 원인

  동명 심볼을 파일 경계 너머로 구분하는 cross-file 네이밍(`computeCrossChunkGlobalNames`)이 preserve-modules 에서 **ESM 출력만** 켜져 있었다(`pm_xchunk_naming` 게이트에 `format == .esm`). CJS 출력에선:
  - **forwarding 썽크**(emitter, chunks.zig)는 `name_seen_count` 로컬 dedup 으로 `let tag$1` 을 만드는데,
  - **본문 참조**(linker, metadata.zig)는 `resolveToLocalName(canonical)` = `tag` 로 rename 한다.

  두 경로가 **공유 맵 없이 독립 계산**해 발산 → forwarding var `tag$1` 은 죽고 본문은 `tag`(b 의 canonical) 를 두 번 참조 → `BB`. ESM 은 전역명 맵을 provider·consumer·본문 셋이 공유해 일치한다.

  ## 수정
  1. `pm_xchunk_naming` 게이트를 **CJS 출력에도** 오픈(`format == .esm or format == .cjs`). 전역명 맵이 채워져 본문 참조·forwarding var 가 같은 `tag$1` 에 합의한다.
  2. CJS forwarding 썽크의 **read** 를 전역명으로 정렬(chunks.zig): provider(ESM-wrap)는 `pm_wrapped_esm_provider`(#4528)로 `exports.tag$1` 을 내므로, `let tag$1; tag$1 = m.tag$1` 이 되도록 read 도 `crossChunkBindingName`(=provider export 키)로 읽는다. 예전 `m.tag`(자연명)는 undefined → `tag$1 is not a function`.

  `pm_esm_wrap_dep_syms`(chunks.zig)는 **preserve-modules × CJS 출력 × ESM-wrap dep** 에서만 채워지므로 read 변경은 이 경로에 정밀 스코프된다.

  `/code-review max` 반영:
  - **reserved-name(`default`) read 회귀 수정**: read 를 `crossChunkBindingName` 으로 쓰면 reserved-name 이 전역명 없을 때(minify/dev) provider **로컬**(`foo`)을 반환해 `exports.default` 과 어긋난다(`m.foo` undefined → TypeError). read = **`전역명 orelse export명`**(provider export 키)으로 정정하고, 첫 루프에서 `pm_reads` 배열에 캡처해 재계산도 제거.
  - **stale 주석 갱신**(chunk.zig): `pm_xchunk_naming` 이 CJS 를 포함하게 됐으므로 `import * as ns` fan-out(증상2) 게이트 주석을 `ESM/CJS` 로 갱신. CJS non-minify `import * as ns` 도 이제 동작(`1|hi`) — 부수 개선.

  ## 검증
  - 증상1: CJS `BC`(수정 전 `BB`), ESM `BC`(무회귀).
  - splitting+preserve+cjs `BC`, 증상3 배럴 `42|F`(CJS/ESM×plain/minify), pure-CJS 동명 `BC` — 무회귀.
  - 회귀 가드: `preserve-modules-cjs.test.ts` 증상1 실행 가드(esm+cjs, node 실행 + 전역명 `tag$1` 방출 pin — 자연명 fallback 과 구분).
  - preserve-modules(-cjs) 39+ pass, splitting 77 pass, zig 전체 test 통과.

  ## 잔여 (#4532 epic)
  - **minify 증상1**: `!minify_identifiers` 로 제외 유지 — identifier mangler(`computeChunkMangling`)가 preserve-modules 서 skip 이라 전역명 미예약 → mangled local ↔ 전역명 충돌 위험. mangler 전역명 예약 후속(ESM-minify 도 동일하게 BB 인 기존 잔여).
  - 증상4(multi-entry 순환), 배럴 자체 exports CJS 직접 `require("./r.js").X`(live getter) 도 별개 근본.

- 311e32d: `--preserve-modules` × CJS 가 통째로 깨지던 것 수정 (#4524).

  ```js
  // legacy.cjs
  module.exports = {
    foo() {
      return 'FOO';
    },
    bar: 42,
  };

  // entry.js
  import d, { foo } from './legacy.cjs'; // ReferenceError: require_legacy is not defined
  const m = await import('./legacy.cjs'); // keys: []  (빈 namespace)
  ```

  근본 원인: **CJS 는 정적 export 가 없어 파일 경계를 넘을 수단이 `require_X` 썽크뿐인데**, preserve-modules 가 그걸 export 하지 않았다. 소비자는 그 썽크를 **렉시컬 참조**했는데 그건 다른 파일의 지역변수다. 즉 preserve-modules 는 CJS 상호작용 **배선 자체가 없었다** — 정적 import 조차 못 썼다.

  **루트커즈**: wrap 된 모듈(CJS `__commonJS` / ESM `__esm`)은 본문이 클로저 안이라 파일 top-level 에 남는 게 **래퍼 심볼뿐**이다 — CJS 는 `require_X`, ESM-wrap 은 `init_X` / `exports_X`. preserve-modules 가 그걸 export 하지 않아 소비자가 **다른 파일의 지역변수**를 렉시컬 참조했다.

  처방: wrap 된 모듈 파일이 래퍼 심볼을 export 하고 소비자가 import 한다. 실제 interop 은 소비자가 자기 preamble(`var d = require_X()` / `(init_b(), __toCommonJS(exports_b))`)로 이미 하고 있으므로 **이름만 건너오면** 그대로 동작한다.

  동적 import 는 소비자가 `.then((m) => __toESM(m.default))` 로 namespace 를 합성한다 — provider 의 `default` 는 **raw `module.exports`** 여야 하므로(방출 파일을 단독 import 했을 때의 node CJS↔ESM 계약) namespace 를 실을 수 없기 때문이다. splitting(#4522)이 provider 에 namespace 를 싣는 것과 대비된다.

  함께 수정: 청크 런타임 헬퍼 주입 게이트가 `needs_cjs_runtime or needs_esm_wrap_runtime` 이라 **`__toESM` 만 필요한 청크를 통째로 건너뛰었다**. preserve-modules 의 소비자는 CJS 도 ESM-wrap 도 없는 순수 ESM 파일이라 `ReferenceError: __toESM is not defined` 가 났다.

  추가: provider(export emit)에만 `format == .esm` 조건이 있어 **`--format=cjs` 에서 어긋났다** — 소비자는 `const { require_X } = require("./x.js")` 를 내는데 provider 는 아무것도 안 깔아 `require_X is not a function`. 두 곳이 `preserveModulesCjsThunkChunk` 단일 술어를 보게 하고, cjs 형식은 `exports.require_X = require_X` 로 깐다.

  추가(코드리뷰): 첫 수정은 `require_X` **절반만** 배선했고 회귀도 하나 만들었다.
  - **CJS 가 ESM 형제를 `require()`** 하면 여전히 깨졌다 — 소비자가 `init_b`/`exports_b`/`__toCommonJS` 를 렉시컬 참조. 가장 흔한 레거시 interop 모양이다. 래퍼 심볼 전반(ESM-wrap 포함)으로 일반화했다.
  - **`export default require_X();` 로 래퍼를 호출하면 안 된다.** CJS 본문이 provider 파일 **평가 시점**에 실행돼 (a) CJS↔CJS 순환이 `TypeError: require_a is not a function` 으로 죽고 (b) 조건부 `require` 의 부수효과가 무조건 시작 시 실행된다. node 는 require 가 lazy 라 순환을 정상 처리한다. 래퍼 **선언만** 내보내 호출 시점을 소비자에게 남겼다(rolldown 은 eager 호출이라 같은 순환 위험을 안는다).
  - **CJS 로부터의 named re-export** 가 `SyntaxError: Identifier 'foo' has already been declared` 였다 — `imports_from` 에 등록된 export 명을 심볼 분기가 먼저 가져갔다. 래퍼 분기를 **먼저** 보게 했다.
  - ⚠️ **헬퍼 게이트 회귀**: `needs_to_esm_runtime` 단독 통과를 허용했더니 일반 `--splitting` 이 깨졌다 — `needsRequireShimForChunk` 가 순수 ESM 청크에서도 돌아 `import { createRequire }` 를 중복으로 깔았다(**파싱 불가**). preserve-modules 로 좁히고 `__toESM` 만 내도록 수정.

- 67bfbe5: `--preserve-modules`(ESM 출력)에서 서로 다른 wrap 된 파일의 **동명 심볼이 소비자 본문에서 붕괴**하던 조용한 오컴파일 수정 (#4532 증상1).

  `--splitting` 에는 있는 파일 간 심볼 네이밍 인프라(`computeCrossChunkGlobalNames` + 소비자 본문 참조 rewrite)가 preserve-modules 에선 `code_splitting and !preserve_modules` 로 꺼져 있었다. 그래서 두 wrap 된 dep 이 각각 `tag` 를 export 하고 소비자가 둘 다 참조하면:

  ```js
  // b.js (a.cjs 가 require 해 ESM-wrap): export function tag(){ return "B"; }
  // c.js (동일):                          export function tag(){ return "C"; }
  // entry.js:
  import { tag } from './b.js';
  import { tag as tag2 } from './c.js';
  console.log(tag() + tag2());
  ```

  |                                | 결과                                     |
  | ------------------------------ | ---------------------------------------- |
  | node 정본 · `--splitting`      | `BC`                                     |
  | `--preserve-modules` (수정 전) | **`BB`** ❌ (두 참조가 한 이름으로 붕괴) |
  | `--preserve-modules` (수정 후) | `BC` ✅                                  |

  ## 수정

  두 게이트를 preserve-modules(ESM 출력)에도 연다:
  - **`module_to_chunk` 대여**(`isCrossChunkConsumer` 의 숨은 스위치) — 없으면 소비자 본문 rewrite 가 죽는다.
  - **`computeCrossChunkGlobalNames`** — 단 **ESM-wrap owner 로 한정**. non-wrap ESM 은 자연명 export, CJS owner 는 re-export barrel 배선(증상3)이 아직 없어, 전역명을 붙이면 provider/consumer 가 어긋난다. ESM-wrap owner 만 provider emit(`pm_wrapped_esm_provider`, #4528)이 전역명을 노출해 양측이 합의된다.

  ## 범위
  - **ESM 출력 + non-minify 한정**:
    - CJS 출력은 소비자가 bare 전역명을 bind 못 해(`require` 라 `var tag$1 = require_c().tag$1` materialize 필요) → 후속.
    - minify 는 identifier mangler 가 전역명을 예약하지 않아(`computeChunkMangling` 은 `code_splitting` 게이트라 preserve-modules 서 skip) 대형 빌드서 mangled local 과 충돌 위험 → 후속.
    - 게이트(`(code_splitting and !preserve_modules) or (preserve_modules and format==.esm and !minify_identifiers)`)로 splitting·CJS-format·minify 는 모두 pre-existing 동작 유지(회귀 없음).
  - 증상 2(`import * as ns` 미바인딩) / 증상 3(re-export barrel 스냅샷) / 증상 4(multi-entry 순환)는 네이밍이 자리잡은 뒤 후속 (#4532 잔여).
  - 회귀 가드: `preserve-modules-cjs.test.ts` 에 동명 심볼 실행 가드(`BC`) + 네이밍 경로 pin(`tag$1` 방출) 추가 — node 로 실제 실행.

- 20a894d: `--preserve-modules --minify`(또는 `--minify-identifiers`)에서 소비자의 **default import** body 참조가 발산해 `foo is not defined`/`TypeError` 로 실패하던 것 수정 (#4579).

  ```js
  // m1.js: export default function foo(){ return "D1"; }
  // entry: import a from "./m1.js"; console.log(a());
  // (minify) → const t = require("./m1.js"); console.log(foo());  // ← import=t, body=foo 발산
  ```

  ## 근본 (per-chunk rename_table 타이밍)

  import 문 로컬명과 body 참조 둘 다 `resolveToLocalName(provider,"default")` → `rename_table` 을 읽는다. 그런데 `computeRenamesForModules` 는 **청크마다** 맨 처음 `clearCanonicalNames()` 로 `rename_table` 을 비우고 현재 청크만 다시 mangle 한다.
  - **import 블록**은 그 clear **전**에 방출돼 provider(m1) 청크의 mangle `foo→t` 를 본다 → `t`.
  - **body 참조**(effective_target)는 소비자 청크 emit 중(clear **후**)에 계산돼 m1 의 mangle 이 wipe된 stale `rename_table` 을 읽는다 → 원본 `foo`.

  default 는 안정된 public export 명이 없어(`module.exports = X`) provider 의 **로컬명**을 써야 하므로 특히 발산한다(named import 는 public 명 `exports.foo` 라 무영향). splitting 은 cross-chunk 전역명이 있어 무영향.

  ## 수정

  import 블록은 rename_table 이 유효한 시점에 이미 올바른 provider-mangled 로컬(`t`)을 구한다. 이를 `deconflictedConsumerLocal` 에서 **무조건** `consumer_import_local`(#4576) 에 기록하도록 바꿔(기존엔 deconflict `local != binding` 일 때만), body 의 effective_target 이 그 값을 읽어 정합시킨다. import 문이 body 참조의 유일 권위. write 는 read(metadata.zig)와 같은 `preserve_modules` 게이트라 splitting 은 생략(낭비 방지).

  이 fix 로 #4576(동명 default)·#4580(default interop) 의 `--minify` 도 함께 풀린다(그 PR 들이 남긴 minify 한계 해소).

  ## 검증
  - 회귀 스위트 `preserve-modules-minify-default-ref.test.ts` **16종**: 단일 default·동명 default 2개·default+named·default class × esm/cjs × **minify/non-minify**(always-write 가 non-minify 도 건드리므로 양쪽 가드).
  - preserve-modules·cross-chunk·splitting·wrapper 통합 326 + zig 전체 무회귀.

  ## `/code-review max` 반영
  - **[3]** 무조건 write 를 `preserve_modules` 게이트로(splitting 은 read 가 gated 라 write 도 낭비 → 생략).
  - **[0]** 테스트에 non-minify 케이스 추가. **[1]** dead stderr 단언 제거(runNode 가 non-zero exit 시 throw → stdout 단언+throw 가 실제 가드). **[2]** 실패 경로 temp-dir 누수 → try/finally.

- 41abf90: `--preserve-modules --minify`(ESM/CJS)에서 서로 다른 wrap dep 의 동명 export 가 붕괴하던 것 수정 (#4532 증상1 minify 잔여). preserve-modules 의 minify 를 splitting 과 **동일한 per-chunk mangle + 전역명 브리지 모델로 통합**한다.

  ```js
  // b.js: export function tag(){ return "B"; }
  // c.js: export function tag(){ return "C"; }
  // a.cjs: module.exports = require("./b.js"); require("./c.js");
  // entry: import { tag } from "./b.js"; import { tag as tag2 } from "./c.js"; import "./a.cjs";
  //        console.log(tag() + tag2());
  // node canonical: "BC"
  // 버그(--minify): "BB"  ← 전역명 게이트가 `!minify_identifiers` 로 닫혀 동명 붕괴
  ```

  ## 배경

  증상1(#4570)이 non-minify 만 고쳤다. minify 는 cross-file 네이밍 게이트(`pm_xchunk_naming`)가 `!minify_identifiers` 로 닫혀 여전히 `BB`. 게이트를 그냥 열면(band-aid) 소비자 함수의 mangled nested 로컬이 전역명(예 aliased import 의 `te`)과 충돌해 shadow → `te is not a function`(silent miscompile, `/code-review max` CONFIRMED). preserve-modules 는 mangle 를 finalize 에서 먼저 하고 전역명은 chunk phase(mangle 이후)에 negotiate 하는데, mangler 가 전역명을 미리 알 방법이 없기 때문.

  ## 수정 (Approach 3 — splitting 과 메커니즘 통일)
  1. **`computeChunkMangling` 을 preserve-modules 에도 오픈**(linker.zig): splitting 처럼 chunk phase(전역명 negotiate **후**)에 per-chunk mangle 을 돌린다. `occupied_names`(= imports_from 의 `crossChunkBindingName` = 전역명 + 별칭)를 예약하므로 mangled nested 로컬이 소비 전역명을 shadow 하지 않는다.
  2. **`pm_xchunk_naming` 을 minify 에도 오픈**(bundler.zig, `!minify_identifiers` 제거): 전역명 브리지가 mangled 이름을 파일 경계 너머로 조율한다. provider 는 `export { mangled_local as public }`(ESM)·forwarding read(CJS)로 브리지 → top-level 을 mangle 해도 소비자는 공개명으로 import 한다(공개 API 계약 유지).
  3. **래퍼 심볼(`exports_X`/`init_X`/`require_X`)을 preserve-modules mangle 후보에서 제외**(linker.zig `collectUnifiedInput`): preserve-modules 는 `preserveModulesWrapperChunk`(#4528)가 wrapper export/declaration 을 **canonical(미-mangle)** 로 직접 찍는다. mangle 하면 본문(codegen rename)은 `var n={}`·`__export(n,…)` 인데 wrapper export 는 canonical `exports_b` 라 undefined. splitting 은 wrapper 를 rename_table 경유 브리지라 mangle 해도 일관돼 제외하지 않는다.

  추가로 `/code-review max` 반영:
  - **이중 mangle 제거**(bundler.zig): preserve-modules 는 per-chunk mangle(모든 모듈이 자기 청크)이 전담하므로 finalize 의 전역 mangle 은 중복 — `compute_mangling` 에 `!preserve_modules` 를 걸어 낭비되는 full-graph mangle 을 끈다(computeRenames 는 유지).
  - **helper virtual module 래퍼도 제외**(linker.zig `is_helper_module` 브랜치): 수정 3 의 가드가 main synthetic 루프에만 있어, wrapped 헬퍼 모듈이 자기 청크가 되면 래퍼가 mangle 되던 갭을 대칭으로 닫음.

  ## 결과
  - preserve-modules minify 도 이제 **top-level 을 mangle**(rollup+terser 모델과 동일) — 공개 export 명은 브리지로 보존, 내부 로컬만 축약. 부수적 size 이점.
  - **ESM-wrap dep 의 동명 export**(a.cjs 가 require 로 wrap 강제) 붕괴·aliased 충돌·reserved default named import·배럴·ns 가 minify 에서 정상.

  ## 검증
  - 새 회귀 스위트 `preserve-modules-minify.test.ts` 38종(esm/cjs × plain/minify): 동명 붕괴 BC, aliased-import 충돌 가드(70 로컬→`te` mangle 강제), reserved default, 배럴, 4-way, cross-file 참조, ns, default 값, CJS require_X 래퍼 — 전부 통과.
  - 충돌 repro: 수정 전 `TypeError` → 후 정상.
  - zig 전체 test 통과, 통합 스위트 무회귀. splitting 무회귀(모든 변경 preserve_modules 게이트).

  ## 잔여 (#4532 epic — 이 PR 범위 밖, non-minify 에도 존재하는 별개 근본)
  - **비-ESM-wrap 동명 export 붕괴**: 동명 provider 가 CJS-flatten(a.cjs) 을 안 거치고 entry 만 import 하면(즉 ESM-wrap 이 아니면) 전역명이 안 붙어 여전히 붕괴(`T1T2T1`). 전역명이 ESM-wrap owner 로 한정돼 있어(chunk.zig, #4559 의도) 비-wrap owner 는 별도. minify·non-minify 동일.
  - **익명 `export default class{}`/`function(){}`** in ESM-wrap 모듈: 선언이 top-level 이 아니라 `__esm` 클로저 안에 assign → `export{X}` 가 미선언 참조(SyntaxError). codegen 문제로 minify·non-minify 동일. 별개 근본.
  - 증상4(multi-entry 순환), 배럴 자체 exports CJS 직접 `require("./r.js").X`(live getter).

- 1e48739: `--preserve-modules`(ESM/CJS)에서 **비-ESM-wrap** 동명 export 를 한 소비자가 여러 파일에서 import 하면 붕괴하던 것 수정 (#4572).

  ```js
  // m1.js/m2.js/m3.js: 각각 export function tag(){ return "T1/T2/T3"; }
  // a.cjs: module.exports = require("./m1.js"); require("./m2.js");   // m1·m2 만 ESM-wrap
  // entry: import { tag as t1 } from "./m1.js"; import { tag as t2 } from "./m2.js";
  //        import { tag as t3 } from "./m3.js"; import "./a.cjs";
  //        console.log(t1() + t2() + t3());
  // node canonical: "T1T2T3"
  // 버그: "T1T2T1"  ← t3 이 m1 의 tag 로 붕괴
  ```

  ## 근본 원인

  소비자 import 블록(emitter, `chunks.zig`)은 같은 export 명이 여러 dep 에서 오면 `import { tag as tag$3 }` 로 **소비자-로컬** deconflict 하는데(provider public 명 `export { tag }` 은 유지 — external API 계약), 소비자 **body 참조**(linker `effective_target`)는 `crossChunkBindingName` = `tag`(m1 과 충돌) 로 붕괴한다. 전역명이 ESM-wrap owner 로 한정(#4559)돼 non-wrap 은 전역명이 없고, import 블록의 `$N` deconflict 는 body 와 공유되지 않았다(코드 주석도 이 divergence 를 인정).

  ## 수정 (rollup 식 — provider public 명 보존)

  전역명을 non-wrap 에 확장하면 provider public export 가 리네임돼 external consumer 가 깨진다(preserve-modules 계약 위반). 대신 **소비자-로컬 deconflict 를 body 와 공유**한다:
  - import 블록이 body codegen(`buildMetadataForAst`)보다 **먼저** 방출되므로, `$N` deconflict 로 정한 소비자-로컬명(`tag$3`)을 `consumer_import_local`(per-chunk transient, `canonical module → export명 → 로컬명`)에 적어 둔다(linker.zig).
  - `effective_target` 가 전역명이 없는 cross-chunk 참조에서 이 맵을 읽어 body 를 같은 이름(`tag$3`)으로 맞춘다. import 문·body 가 일치하고 provider 는 `export { tag }` 그대로다.

  `/code-review max` 반영:
  - **explicit preserve-modules 게이트**: `consumer_import_local` 의 write(chunks.zig)·read(effective_target)를 `preserve_modules` 로 명시 게이트(암묵적 `!has_global` 대신). splitting 은 전역명이 있어 이 경로를 안 타므로 무영향이 코드에 드러난다.
  - **borrowed `loc` UAF 회피 명시**: map 은 non-wrap(.none) canonical 에서만 채워지므로, per-chunk 수명 borrowed `loc` 이 esm-wrap 전용 `export_getter_overrides` 경로로 안 흘러감을 주석에 못박음(renames 경로는 이미 dupe).

  ## 검증
  - 회귀 스위트 `preserve-modules-nonwrap-samename.test.ts` 24종(esm/cjs × plain/minify): 혼합(wrap+non-wrap), 순수 non-wrap, 동명 const, re-export 배럴, 다단계 re-export 체인, 2-consumer — 전부 통과(수정 전 전부 붕괴).
  - provider public 명(`export { tag }`)·entry 자체 export 자연명 유지 확인.
  - zig 전체 test, 통합 스위트 무회귀. splitting·단일 번들 무영향(write/read 모두 preserve_modules 게이트).

  ## 잔여 (별개 근본 — #4576)
  - **동명 `export default` / `export { foo as tag }`**(export 명 ≠ 소비자 로컬명): import 블록의 `key != binding` 분기가 `$N` deconflict·map 기록을 안 해 로컬명 중복(default esm=SyntaxError·minify=silent ND1ND1·cjs 별도). binding-keyed deconflict + cjs/minify emit 경로별 처리 필요. #4572 인프라(`consumer_import_local`)를 확장하는 후속.

- de1e03c: `--preserve-modules`(ESM 출력)에서 `import * as ns` (ESM-wrap dep) 의 멤버 접근이 `ReferenceError` 나던 것 수정 (#4532 증상2).

  ```js
  // dep.js:  export const val = 42; export function greet(){ return "G"; }
  // wrap.cjs: module.exports = require("./dep.js");   // dep 를 ESM-wrap 강제
  // entry.js:
  import * as ns from './dep.js';
  import './wrap.cjs';
  console.log(ns.val + '|' + ns.greet()); // 버그: ReferenceError: val is not defined
  ```

  ## 근본 원인

  `ns.val`/`ns.greet()` 는 linker 가 bare `val`/`greet` 로 **평탄화**(namespace member rewrite)하는데, direct leaf `import * as ns` 의 멤버는 `computeCrossChunkLinks` 의 어느 경로도 소비자 청크 `imports_from` 에 등록하지 않는다(namespace binding 은 canonical 이 없어 import_bindings 루프서 skip, consumer-side 루프는 namespace **re-export**(`imported="*"`)만 잡음). 그래서 `computeCrossChunkGlobalNames` 가 그 멤버를 못 보고 → 전역명 없음 → 평탄화가 bare local 로 폴백 → provider 도 export 안 함 → 소비자 청크서 미정의.

  ## 수정

  `computeCrossChunkLinks` 의 consumer-side namespace 루프에 **direct leaf namespace import 브랜치**를 추가: `nsReExportTarget`(namespace re-export)이 null 인 direct `import * as ns` 이고 dep 가 다른 청크면 `fanOutModuleExports(chunk, dep)` 로 dep 의 export 를 `imports_from`/`exports_to` 에 등록한다. 그러면 증상1이 켠 인프라가 그대로 발화 — `computeCrossChunkGlobalNames`(wrap 은 전역명, non-wrap ESM 은 자연명), provider export, 소비자 import·바인딩, 평탄화 rewrite. member-only(`ns.val`)·value-use(`Object.keys(ns)`) 둘 다 커버(후자는 소비자가 imported 멤버로 ns 객체 합성).

  ## 범위 (code-review 반영)
  - 게이트 = 증상1 공유(`chunk_graph.pm_xchunk_naming` = preserve-modules + ESM + non-minify **+ non-dev**) + dep `wrap_kind != .cjs`.
    - **non-wrap ESM(.none)도 등록**: plain ESM dep(가장 흔함)도 같은 평탄화라 wrap-only 게이트면 똑같이 깨진다. CJS dep 은 cjsNs interop 별경로라 제외.
    - **`!dev_mode` 추가**: dev 는 namespace member rewrite 가 wrapped local 을 써 negotiated 전역명 경로를 안 탄다.
    - `seen_ns_target` dedup 으로 같은 dep 반복 DFS 방지. splitting·CJS·minify·dev 는 pre-existing 유지.
  - 회귀 가드: `preserve-modules-cjs.test.ts` 에 실행 가드 3종 — wrap-ESM dep(`42|G`)·plain non-wrap ESM dep(`7|P`)·value-use `Object.keys(ns)`(`greet,val|42`), + fan-out 경로 pin(멤버 cross-chunk import 확인). node 로 실제 실행.
  - 잔여(#4532): 증상 3(re-export barrel) / 4(multi-entry 순환) / CJS·minify / barrel-namespace 전역명 collision(비-.esm owner).

- e66329b: `--preserve-modules --platform=react-native`(+`--preserve-modules-root`)에서 **class 를 export** 하면 로드 실패하던 것 수정 (#4574).

  ```js
  // b.js:  export class Bar { greet(){ return "bar"; } }
  // a.cjs: module.exports = require("./b.js");   // b 를 ESM-wrap 강제
  // entry: import { Bar } from "./b.js"; import "./a.cjs"; console.log(new Bar().greet());
  ```

  RN 다운레벨은 class 를 `__classCallCheck`/`__extends` 헬퍼로 낮추고 그 헬퍼를 runtime helper **virtual module** 에서 import 한다. 두 버그가 겹쳐 있었다:

  ## 버그 1 — 헬퍼 이름 이중 선언 (SyntaxError)

  transform 이 헬퍼를 `var __classCallCheck = function(){…}` 로 인라인한다. 링커가 그 헬퍼를 별도 모듈에서 `import { __classCallCheck }` 로도 가져오면, 인라인 initializer 는 elide 되지만 ESM-wrap hoisting 이 수집한 **이름**이 import 와 이중 선언(`var __classCallCheck` + `import { __classCallCheck }` → `Identifier '__classCallCheck' has already been declared`).

  **수정**: `emitEsmWrappedModule`(esm_wrap.zig)에서 **helper-module import 로컬명을 hoisted var 에서 제외** — import 문이 그 바인딩을 선언하므로 진짜 소스. 단:
  - **`preserve_modules` 로 게이트** — non-preserve 는 헬퍼를 별도 모듈에서 import 하지 않고 **inline** 하며(is_helper hoist 의 `var __extends; __extends = …` assign-only preamble, #1209), 그 var 는 필요하다. 제외 필터를 non-preserve 에 걸면 회귀하므로 preserve-modules 로 한정.
  - **키는 `getCanonicalByRef`**(rename 반영) — hoisted 이름이 resolveNodeName 이라 raw 로 매칭하면 minify/deconflict 시 놓친다.
  - **필터 후 남은 이름이 0 이면 `var` emit 자체를 건너뜀** — 모든 hoisted 이름이 helper import 인 모듈에서 `var ;`(SyntaxError)가 되던 것 방지.

  ## 버그 2 — 헬퍼 모듈 import 경로 오류 (ERR_MODULE_NOT_FOUND)

  virtual helper 모듈은 outdir **최상위**에 놓이는데(bare sanitize id `runtime-class-call-check`), `computeRelativeImportPath` 가 root 아래가 아닌 그 bare id 를 소스의 **원본 절대 dir** 기준으로 상대 계산해 `../../../../runtime-…` 가 됐다.

  **수정**: dep 이 bare id(virtual helper)면 outdir 최상위 파일로 취급해 상대 계산. src 가 root 아래면 src_rel dir 에서, **src 도 root 밖이면**(RN 모노레포 hoisted dep) stem-only 로 최상위에 놓이므로 형제 `./runtime-…` 로.

  ## 검증
  - 회귀 스위트 `preserve-modules-rn-class.test.ts` 8종:
    - 4종(esm/cjs × plain/minify): named/익명 default/`extends`/plain function class + 헬퍼 import → `NDPE-B` (수정 전 SyntaxError·ERR_MODULE_NOT_FOUND).
    - `[0]` 2종: non-preserve ESM-wrap × RN downlevel 이 헬퍼 var 를 보존하며 정상 실행(`E-B`).
    - `[1]` 2종: out-of-root 소스의 헬퍼 경로가 `./runtime-…` 로 정상(`W`).
  - zig 전체 test, preserve/wrapper/cross-chunk 통합 스위트 무회귀.

  ## 한계
  - `--preserve-modules-root` 미지정 시 virtual helper 경로 계산은 출력 base 추론과 어긋나 여전히 부정확(RN/Metro 는 project root 를 주므로 실사용 영향 없음). 별도 base-추론 이슈로 후속.
  - out-of-root **non-helper 모듈**의 entry→module 지정자(같은 dir 이 아닐 때)는 이 PR 범위 밖의 일반 base-추론 문제로 남는다.

- 62eef66: `--preserve-modules` 에서 서로 다른 파일이 **같은 로컬명으로 `export default`** 하고 한 소비자가 둘 다 default import 하면 `SyntaxError: Identifier 'foo' has already been declared` 로 파싱 실패하던 것 수정 (#4576).

  ```js
  // m1.js: export default function foo(){ return "D1"; }
  // m2.js: export default function foo(){ return "D2"; }
  // entry: import a from "./m1.js"; import b from "./m2.js"; console.log(a() + b());
  ```

  방출(esm) 이 `import { default as foo }` 를 두 번 내 `foo` 중복 선언으로 깨졌다.

  ## 근본

  소비자 import 블록(chunks.zig)의 `$N` deconflict 는 **`key == binding`**(export 명 == 로컬명) 분기에서만 했다. default 는 key=`default`, binding=`foo`(익명은 `_default`)라 **`key != binding` 분기**로 가는데 그 분기가 deconflict 를 안 해 로컬명이 여러 dep 에서 중복됐다. #4572(named 동명)와 같은 계열이지만 emit 분기가 다르다.

  ## 수정

  **선언되는 소비자-로컬은 항상 binding** 이므로, esbuild/rollup 리네이머처럼 **소비자 청크의 "이미 쓰인 로컬명" 집합(`used_locals`)으로 유일 이름을 발급**한다(`mintConsumerLocal`): 비었으면 binding 그대로, 이미 쓰였으면 `binding$N`(N=2,3,… 중 `used_locals`·다른 binding 의 자연명 집합에 없는 첫 이름). 두 emit 분기(`key==binding` 축약 / `key!=binding` alias)와 ESM-wrap dep 의 `let X;` forwarding 사이트(#4528)가 **같은 `used_locals` 를 공유**한다. deconflict 된 이름은 `consumer_import_local`(#4572) 맵에 기록해 body 참조(effective_target)를 맞춘다.

  핵심은 **per-binding 카운터가 아니라 집합 기반 유일성**이다 — 카운터는 한 그룹의 `foo$2` 가 다른 심볼의 자연명 `foo$2`(또는 사용자 심볼)와 충돌할 수 있다(아래 검증 [0]). 이름이 고정된 심볼(전역명 `has_global`·lazy)은 pre-pass 로 `used_locals` 에 먼저 예약해, 동명 plain 로컬이 그 이름과 충돌하면 순서와 무관하게 deconflict 된다(아래 [1]). `export const foo` + `export default function foo` 같은 cross-branch 충돌도 같은 집합으로 해소된다.

  ## 검증
  - 회귀 스위트 `preserve-modules-samename-default.test.ts`: named/익명 default·cross-branch·3-way + **[0]** dedup 이름이 자연 `foo$2` 심볼과 충돌 회피(→`foo$3`)·**[1]** 전역명 고정 default + plain 동명(import 순서 무관 `PW`) — esm plain/whitespace/syntax minify. cjs 는 중복 로컬 선언이 없고 deconflict 됨을 emit 으로 확인.
  - preserve-modules 160·cross-chunk/splitting/wrapper 186 통합 + zig 전체 test 무회귀.

  ## `/code-review max` 반영

  max 리뷰가 초기 커밋(per-binding 카운터)에서 두 correctness 회귀를 짚어 집합 기반(`used_locals`)으로 재설계했다:
  - **[0]** dedup `binding$N` 이 다른 binding 의 자연 `$N` 명과 충돌(재현) → `used_locals`+자연명 집합으로 유일성 판정.
  - **[1]** `!has_global` 게이트가 전역명 default 를 dedup 에서 제외해 순서-의존 중복(재현) → 고정명 pre-pass 예약.
  - **[2]** 중복 alias 분기 → `key != local` 단일 분기로 병합. **[3]** cjs 테스트 vacuous → positive 단언 추가.

  ## 별개 선행 버그(별도 후속)
  - **`--minify-identifiers`**: mangler 가 소비자 default import 의 로컬은 개명하는데 body 참조는 다른 심볼로 취급해 발산(silent). 이 fix 유무와 무관하게 main 도 동일 — mangler 심볼-정체성 문제로 별도.
  - **cjs default interop**: `module.exports = foo` provider 를 소비자가 `{ default: foo }` 로 구조분해해 `foo is not a function`. 단일 default 도 실패(중복과 무관). 이 fix 로 중복선언 SyntaxError 는 제거되지만 interop 오류는 별도.

- 40e3d82: `--preserve-modules` × wrap 된 모듈의 남은 결함 3건 수정 (#4528). 셋 다 빌드 exit 0 · 실행만 실패였다.

  ## 1. wrap 된 ESM dep 의 named import 가 아예 바인딩되지 않았다

  ```js
  // b.js  (CJS 가 require 하므로 ESM-wrap 됨)
  export function tag(){ ... }
  // entry.js
  import { tag } from "./b.js";   // → ReferenceError: tag is not defined
  ```

  **wrap 종류마다 규칙이 다르다** — 이걸 놓쳤다.
  - **CJS**: 본문 **전체**가 `__commonJS` 클로저 안 → 파일 top-level 에 export 명이 없다(래퍼뿐). 그래서 심볼을 import 하면 provider 가 내지도 않는 이름을 가져와 SyntaxError.
  - **ESM-wrap**: 클로저에 들어가는 건 **부수효과 문장뿐**이고 `function tag(){}` 같은 **선언은 파일 top-level 에 남는다**. 소비자도 bare 로 참조한다(단일 번들과 동일).

  CJS dep 만 심볼 목록을 버리고, ESM-wrap dep 은 래퍼 **와 함께** 심볼도 가져오도록 했다. provider 쪽도 두 군데 전제가 거짓이었다 — "codegen 이 entry 모듈의 `export {}` 를 이미 낸다"(ESM) / "emitCjsEntryExports 가 이미 깐다"(cjs) — wrap 된 모듈은 둘 다 안 한다(`__export(exports_X, …)` 로 들어간다).

  ## 2. `--minify` 에서 래퍼 이름이 3자 불일치

  ```js
  // b.js (소비자)          // a.js (provider)
  import{o}from"./a.js"     export{require_a}
  var a = require_a();      // ← 본문은 또 다른 이름
  ```

  `rename_table` 이 **청크별**이라 provider emit 시점과 consumer emit 시점에 같은 심볼이 다른 이름으로 해석됐다. 래퍼 선언은 emitter 가 **직접** 찍어서 codegen 의 rename 대상이 아니다(= 본문은 canonical 을 쓴다) → **canonical 하나로 통일**하면 본문·provider·consumer 3자가 항상 일치한다.

  ## 3. CJS user entry 가 본문을 실행하지 않았다

  wrap 된 CJS 진입점은 아무도 `require_X()` 를 부르지 않아 **본문이 아예 실행되지 않았다**(`console.log` 조차 안 찍힘). 진입점만 직접 호출한다 — dep 는 여전히 lazy 다(eager 호출은 CJS 순환을 죽인다, #4526).

  ⚠️ preserve-modules 는 **모든 모듈이 자기 `entry_point` 청크**라 청크 종류로는 진입점을 못 가른다 — 모듈의 `is_entry_point` 플래그를 봐야 한다.

  추가(코드리뷰): 첫 수정이 **회귀 4건**을 만들었다.
  - **`module.exports = require_X()` 가 exports 객체를 교체**해, 바로 위에서 깐 `exports.require_X` 를 지웠다 → 이 entry 를 import 하는 다른 파일의 forwarding 썽크가 `undefined.apply` 로 죽는다. 교체 뒤 **재부착**.
  - **`pm_entry_call` 이 `.cjs` 만 봐서** ESM-wrap user entry 는 여전히 본문 미실행이었다(같은 결함의 절반). `isWrapped()` 로 넓혔다.
  - **cjs 의 `exports.X = X` 는 값 스냅샷**인데 ESM-wrap 모듈의 `const`/`class` 는 `__esm` 클로저(=`init_X()`) 안에서 **늦게 대입**된다 → 파일 top-level 스냅샷은 **undefined**(함수 선언만 hoisting 으로 우연히 살아남아 버그가 가려졌다). provider 는 **getter** 로 노출, 소비자는 **init 시점 갱신**. ⚠️ 선-init 은 답이 아니다 — ESM-wrap 끼리 순환하면 아직 미평가인 상대의 `init_Y`(undefined)를 부른다.
  - **회귀 가드가 무력했다** — `buildPm` 에 `minify` 파라미터를 넣는 편집이 조용히 실패해 `--minify` 테스트가 minify 없이 돌고 있었다. 이제 esm/cjs × plain/minify 매트릭스를 실제로 돈다.

  추가(코드리뷰 3차): 앞선 수정이 **실제로는 동작하지 않았다.**
  - **소비자 forwarding 이 심볼 갱신을 `init_X()` 호출 _전에_** 했다 → 값이 `__esm` 클로저 안에서 대입되므로 **여전히 undefined** 였다(init 은 memoize 라 재갱신 기회도 없다). **함수 선언만 hoisting 으로 살아남아** 테스트가 통과했고, 그 테스트는 **import 순서 덕에 provider 의 init 이 먼저 돌아** 버그를 가리고 있었다 — 내가 "제거했다" 고 주장한 바로 그 은폐 패턴이다. init 을 먼저 돌리고 그 다음 갱신하도록 고쳤다.
  - **동명 심볼을 내는 wrap 된 dep 이 둘이면 `let tag;` 가 중복 선언**돼 파싱 불가였다. 심볼 분기와 같은 `$N` deconflict 를 적용했다.

- 9593983: 증분 emit 캐시가 provider 의 graph-derived emit 상태 변경을 놓쳐 stale 바이트를 재사용하던 버그 수정 (#4535, emit-캐시 층).

  ## 증상

  non-dev 증분 빌드(dev server / NAPI `rebuild()`)에서 **provider 모듈 변경이 소비자의 방출 바이트를 바꿔야 하는데** 소비자가 cache-hit 으로 **옛 바이트를 재사용** → 조용한 오컴파일. 예: 소비자가 import 한 CJS 가 다른 모듈이 `require()` 를 추가해 `wrap_kind` 가 flip 돼도, 소비자 source/mtime 은 그대로라 interop emit 이 옛 형태로 박제. re-export barrel 을 통해 origin 이 심볼을 rename 하면 소비자가 옛 이름을 참조해 `ReferenceError`.

  ## 루트커즈

  `compiled_cache.computeInputHash` 는 소비자 자신의 상태(mtime/source/options/used_exports/import path)만 해시하고, **provider(및 그 전이 dep)의 post-link emit-영향 상태**(wrap_kind·exports_kind·canonical 이름·래퍼명·상수값·export 순서 등)는 안 본다. import record 는 "어디로 resolve 됐나(path)"만 보고 "그 대상이 어떤 wrap/export 인가"는 안 본다.

  ## 수정 — Merkle deep-fold
  - `Linker.emitFingerprint(m)` = 모듈의 **local** emit-영향 상태 해시: Module 필드(wrap*kind·exports_kind·has_cjs_export_signal·can_skip_cjs_default_interop·uses_top_level_await·isInCycle) + 래퍼명(require*/init*/exports*/synthetic) + export 별(exported_name·자기 canonical·자기 const 값), **order-dependent**(export 순서가 소비자 inline namespace object 순서를 바꾸므로).
  - `Linker.emitDeepFingerprint(M)` = `local(M) *31 +% Σ deep(dep)` (Merkle) — `import_records` 재귀(require.context 대상은 `rec.context_resolved_paths`→`path_to_module` 로 해석). **re-export barrel 을 통한 origin 의 전이 상태(이름·wrap·star `export *`)를 자동 흡수**한다.
  - `computeInputHash` 가 각 resolved import 대상(+ 모듈 **자신**)의 **deep** fingerprint 를 키에 접어 provider 변경 시 소비자 cache miss 를 유발.
  - **자신의 fingerprint 도 접음**: 다른 모듈이 `require()` 를 추가해 이 모듈의 wrap_kind 가 flip 되면 자기 source 불변이어도 자기 emit 이 바뀌므로.
  - **non-dev 전용**: dev 는 모듈을 registry(path-id)로 래핑해 provider 변경이 소비자 바이트를 안 바꾸므로 stale 재사용이 정답(HMR 핫패스 보호 — emit_fps 빈 slice).
  - 사이클: on-stack 재방문 시 local 만 반환해 무한재귀 차단. 깊이 상한(4096)으로 매우 깊은 선형 체인의 native stack overflow 방어.
  - `is_included`(tree-shaking)는 증분 경로에서 빌드 간 비결정적이라 fingerprint 제외(provider dead/alive 는 used_export_names + path-set clear 로 커버).

  ## 범위 / 분리 (별도 이슈)
  - **커버**: wrap_kind flip · exports_kind · canonical/래퍼 이름 · export 재정렬 · **named/star re-export barrel 통한 origin rename**. warm≡cold 회귀 가드 4종(wrap_kind flip · named barrel rename · export reorder · star barrel rename).
  - **require.context 확장 대상**: `context_resolved_paths`→`path_to_module` 로 fold(구조적 커버). ⚠️ live warm≡cold 가드는 플러그인이 context_resolved_paths 를 채워야 가능해 유닛으로는 미검증(#4538 과 동일 제약) — emitter/forEachWrapperImportTarget 와 동일 해석 경로라 구조적 정확.
  - (provider const 값도 local fp 에 접히나, 상수 인라이닝의 실제 stale 는 대개 #4544 AST-mutation 층이 지배 — 그쪽에서 종결.)
  - **#4544 (const-materialize AST-mutation)**: `export const N=42` 류 인라이닝은 tree_shaker 가 소비자 AST 를 파괴적 in-place mutation(`z`→`1`)하고 그게 `module_store` 에 남는 **두 번째 캐시 층**. Merkle 이 소비자를 정확히 miss 시켜도 재emit 이 mutated AST 를 써서 여전히 stale — emit-캐시 fp 범위 밖.
  - **잔여(비-회귀, 후속)**: 사이클 back-edge 로만 도달하는 전이 provider(완전 정확엔 SCC 축약 필요, #4545); node/babel interop mode(provider 의 importer 방향 의존)·shared-ns var 이름. 모두 **단조 안전**(fp 는 해시 입력을 추가만 → 새 false-hit 불가; 미해시분은 fp 미도입 시와 동일 stale, 회귀 아님).

  검증: zig build test 6231/6231 · effect/zod/three cold 빌드 byte-identical(fp 는 compiled_cache 경로 전용) · integration 4247 pass(known flake 2종 제외).

- 9433f96: reg_split(iife/umd/amd)·cjs 에서 **여러 entry 가 공유하는 `--run-before-main`** 이 common 청크로 갈 때 entry 가 그 init 을 잘못된 형태로 가져와 실패하던 것 수정 (#4555).

  ```js
  // zntc --bundle a.js b.js --splitting --format=iife --run-before-main=setup.js
  // (a·b 공유라 setup → common chunk)
  ```

  ## 근본

  `emitRunBeforeMainCrossImports` 가 **포맷 무관하게 ESM `import { init_setup } from "chunk"`** 를 냈다:
  - iife/umd/amd: 그 import 가 factory 함수 **안**이라 `SyntaxError`.
  - cjs: CommonJS 출력에 ESM import → 로드 불가.
  - esm 만 top-level import 라 유일하게 정상이었다.

  메인 cross-chunk import 블록은 포맷별로 다르게 내는데(reg_split=`__zntc_require`, cjs=`require`, esm=`import`), RBM cross-import 만 그 분기를 안 타 항상 ESM 이었다.

  ## 수정

  `emitRunBeforeMainCrossImports` 를 **포맷-aware** 로 — 메인 import 블록과 동일한 결합:
  - reg_split → `const { init_setup } = __zntc_require("<reg_id>");` (레지스트리)
  - cjs → `const { init_setup } = require("<path>");`
  - esm → `import { init_setup } from "<path>";` (기존)

  `reg_ids` 를 호출부에서 넘겨 dep 청크의 레지스트리 id 를 조회한다.

  ## `/code-review max` 반영
  - **[3]** cjs-wrap RBM 이 청크에서 raw-require 되면 메인 cross-chunk 블록(#4541)이 `const require_X =
function(){…}` forwarding 으로 이미 바인딩 → RBM cross-import 가 또 `const {require_X}=require()` 를
    내면 **이중 선언 SyntaxError**(재현). 청크가 raw-require 하면 cross-import skip(메인 바인딩 재사용),
    안 하면(run_before_main 만) 유지. esm-wrap 은 항상 유지.
  - **[4]** dep 경로에서 `explicit_file_name` 을 `preserve_modules` 보다 먼저 검사(메인 블록·파일명
    생성부와 동일 순서). **[2][5]** importer_dir·결합 형태를 루프 밖으로. **[0][1]** 테스트에 minify·
    `node --check` 파싱 검증·umd 런타임·cjs-wrap 두 케이스 추가.

  ## 검증
  - 회귀 스위트 `reg-split-shared-rbm.test.ts` 13종: iife/umd/amd(ESM import 없음+파싱 유효, minify 포함)·
    iife/umd 로드-순서 실행·cjs 직접 실행(`SETUP_DONE`)·esm 회귀·cjs-wrap RBM(import함/안함)·cjs minify 파싱.
  - polyfill-rbm 8·splitting·preserve-modules-cjs·manual-chunks 175 통합 + zig 전체 무회귀.

  ## 한계
  - **cjs `--minify` RBM**: common 청크가 wrapper 명 `init_X` 를 mangle(`n`)하는데 entry 는 미mangle
    `init_setup` 참조 → `init_setup is not a function`. #4579 계열 per-chunk rename_table 발산으로 이 fix
    범위 밖(non-minify·reg_split 은 정상). RBM 이 wrapper init 을 **명시 호출·cross-chunk 바인딩**하는
    유일 케이스라 일반 side-effect import(init 미호출)엔 없음. 별도 후속.

  - iife/umd/amd multi-chunk 는 청크가 **로드 순서대로**(common → entry) 등록돼야 `__zntc_require` 가 동작한다(브라우저 script 태그 순서). 이는 RBM 이 아닌 **일반 cross-chunk 도 동일한 기존 제약** — 이 fix 로 RBM 이 그 메커니즘과 parity 가 된 것이고, Node 직접 실행의 common-청크 미로드는 별개 층. cjs/esm 은 require/import 가 청크를 로드하므로 직접 실행도 정상.

- 7916018: `--format iife|umd|amd --splitting` 에서 `run_before_main` 모듈이 `manualChunks` 로 다른 청크에 분리되면 entry 청크에 ESM `import` 를 방출해 SyntaxError 나던 버그 수정 (#4552). RBM 모듈을 entry 청크에 **co-locate** 한다.

  ## 증상

  `--format iife --splitting` + `runBeforeMain: ['./setup.js']` + `manualChunks` 로 setup.js 를 별도 청크로 빼면, entry 청크에 `import { init_setup } from "./rbm-chunk.js";` 가 나온다. reg_split 청크는 `(function(g){...})` self-register IIFE 라 top-level ESM import = `SyntaxError: Unexpected token '{'`. 빌드 exit 0 · 실행만 실패.

  ## 루트커즈

  reg_split(iife/umd/amd)은 registry 모델(`__zntc_require`)이라 다른 청크의 RBM 을 근본적으로 실행할 수 없다: 그 RBM 은 `var init_X = __esm({...})` (lazy)로 감싸지고 init 심볼이 factory 스코프 밖으로 안 나온다. 그래서 entry 청크가 (a) ESM `import`(IIFE 서 무효 문법) (b) `__zntc_require`(factory 실행하나 RBM body 미실행) (c) scope 밖 `init_X()` 호출 — 셋 다 깨진다. RBM 은 **entry 앞에서 실행돼야 하므로 애초에 split 되면 안 된다**(Metro 도 runBeforeMainModule 을 번들 최상단에 두고 split 하지 않음).

  ## 수정 — RBM co-location (reg_split 한정)

  chunk.zig 의 manual 청크 배정에서 **run_before_main 클로저를 제외**한다 — dynamic import 대상(#1848/#1849)·user entry(#4553)가 이미 제외되는 것과 같은 방식. `GenerateOptions.run_before_main` + `reg_split` 로 받아 `rbm_modules` set 을 만들고, manual seed 수집(resolver·record)·Phase 2.5 BFS 전파에서 skip. RBM 은 entry 의 dep 로 링크돼 있어(build_flow linkExecutionRoots) 제외되면 entry 청크에 자연히 co-locate 된다. 매칭된 **non-RBM** 모듈은 종전대로 manual 로.
  - **reg_split 한정**(iife/umd/amd): esm/cjs 는 cross-chunk RBM 이 valid ESM `import` 로 동작하므로 사용자의 manualChunks 배치를 **존중**(강제 co-locate 안 함). reg_split 아닐 땐 `rbm_modules` 가 비어 exclusion no-op.
  - **최상위 RBM 만이 아니라 클로저 전체**: RBM 이 import 한 모듈(transitive static dep)이 manual 로 빠지면 entry prelude(emitter `collectRunBeforeMainClosure`)가 그걸 cross-chunk 참조해 똑같이 깨진다 → RBM 클로저 전체를 제외.
  - manual 미설정이면 스캔 자체를 skip.

  ## 범위 / 후속
  - **단일 entry**(RN 전형, RBM 의 실사용): 완전 해결(공유 없음 → RBM 은 entry 청크에만).
  - **여러 entry 가 같은 RBM 공유**: RBM 이 `common` 청크로 가는데, zntc 는 1 모듈 = 1 청크라 각 entry 청크로 **복제(co-locate)가 불가** → registry-native(common 청크 eager-run) 필요 → **#4555 후속**. main 에서도 pre-existing(이 수정이 회귀 아님).
  - **degenerate 조합**(같은 co-location 한계, #4555 영역): (a) manual 청크의 라이브러리가 app 의 RBM 을 import(entry 스코프 init 심볼 미도달), (b) RBM 이 동시에 `import()` 대상/federation-expose 라 Phase 1b 에서 자기 dynamic 청크가 됨. 둘 다 reg_split 에서 cross-chunk 참조 → 실사용 거의 없음.

  참조: Metro `getModulesRunBeforeMainModule` = 번들별 최상단 co-locate(split 안 함). rollup/esbuild 는 run_before_main 개념 없음.

  ## code-review 반영
  - **[reg_split 게이트]**: RBM co-location 은 **reg_split 한정** — esm/cjs 는 cross-chunk RBM 이 valid ESM import 로 동작(테스트가 `node` 실행으로 확인). 처음엔 무조건 제외라 esm/cjs 의 사용자 manualChunks 배치를 무성 무효화했다.
  - **[클로저]**: 최상위 RBM 만이 아니라 **transitive static 클로저** 를 제외(emitter `collectRunBeforeMainClosure` 가 prelude 로 끌어오는 것과 일치) — RBM 이 import 한 모듈이 manual 로 빠지면 여전히 cross-chunk break.
  - **[DRY]**: `reg_split = (iife|umd|amd) and !preserve_modules` 를 하드코딩하던 4곳(bundler + emitter 3)을 기존 미사용 헬퍼 `Format.isWrappedFormat()` 로 통일 — 청커 게이트와 방출부가 어긋나 초록 빌드로 버그 재발하는 드리프트 차단.
  - manual 미설정이면 rbm_modules 빌드 skip.

  검증: zig test(chunk_test #4552 co-locate 유닛) · esm/cjs/iife/umd/amd × manualChunks-RBM `node` 실행(`ENTRY sees DEV_SET`, ESM import·별도청크 없음) · 클로저·esm-존중 가드 · 인접 polyfill-rbm/manual-chunks/splitting 통과.

  Closes #4552

- 6881eb0: #4533(주입된 래퍼 참조가 소비자 스코프 바인딩에 가려짐)의 **edge 모드** 커버 (#4538).

  #4533 은 cold 공통 케이스를 닫았고, 근본 원인(zntc non-minify 리네이머가 scope-0 중심)의 잔여 edge 를 여기서 메운다.

  ## 1. 런타임 헬퍼명 shadow — ESM 소비자 **scope 0**(top-level)

  ESM 소비자가 CJS 를 import 하면 `__toESM(require_x())` 가 소비자 scope 0 에 주입되는데, 예전엔 스캔이 ESM 소비자의 scope 0 을 건너뛰어(래퍼명은 #4530 예약이 담당) 사용자의 top-level `function __toESM(){}` 이 가려졌다 → `TypeError`. 이제 소비자 **전 스코프**(0 포함)를 대조한다 — 래퍼명은 skip-guard(#4530 이 이미 개명)로 no-op, 헬퍼명만 새로 커버.

  ## 2. `require.context` 로 도달하는 래퍼

  소비자 스캔이 `rec.resolved` 만 따라가 `require.context` 매치 모듈(`context_resolved_paths` 로 해석, `rec.resolved`=none)을 빠뜨렸다. 이제 emitter 와 **동일 경로**(`context_resolved_paths`→`path_to_module`→`getModule`)로 그 래퍼도 검사한다.

  ## 3. HMR/incremental warm 재빌드 fingerprint

  `resolveWrapperConsumerShadows`(#4533)는 CJS 소비자의 scope 0(클로저 지역)도 개명하는데, `moduleFingerprint`(G2)는 CJS scope-0 사용자 로컬을 제외한다 → warm 재빌드에서 scope-0 shadow 바인딩이 새로 생겨도 fingerprint 불변 → stale snapshot 재사용 → shadow 재출현. CJS scope-0 이름을 fingerprint(G5)에 접어 넣어 그 변화를 잡는다.

  ## 범위
  - 커버: 위 3종(전부 code-review max CONFIRMED). ESM scope-0 헬퍼는 통합 가드, fingerprint 는 renameReuseGuard 단위 가드(둘 다 비-공허 확인).
  - **미해결(장기)**: HMR rename-reuse 스냅샷이 nested rename 시 통째 폐기돼 warm 이 full 재계산으로 떨어지는 **perf** 저하(정확성 유지). 근본 처방=non-minify 에도 mangler급 scope-aware 리네이머(#4538 원 이슈에 기록).

  검증: zig build test 6226/6226 · effect/zod/three --minify byte-identical(size 0).

  ## code-review 반영 (2차)
  - **[0] fingerprint 상쇄 버그**: CJS scope-0 fold 를 nested(0xc0)와 **다른 seed(0xc1)** 로 — 같은 seed·같은 누산기면 이름이 scope-0↔nested 로 **이동**할 때 상쇄돼 fingerprint 불변(stale reuse). unit 가드 추가(비-공허 확인).
  - **[3] fold 과잉무효화**: `moduleImportsWrapped` 게이트 추가 — wrapped import 가 있는 CJS 모듈만 scope-0 을 fold(안 그러면 shadow 불가능한 CJS 편집마다 warm reuse 상실).
  - **[1] require.context per-chunk 예약**: computeRenamesForModules 의 참조측 예약이 `require_context` 레코드(rec.resolved=none)를 빠뜨려 pickConsumerShadowName 후보가 형제 래퍼와 겹칠 수 있던 것 — context_resolved_paths 도 reserveWrapperNames.
  - **[5] require.context \_\_toESM 과잉**: emitter 는 context 자리에 \_\_toESM 을 안 주입 → deconflictConsumerShadows 에 `inject_to_esm` 플래그로 제외.
  - **[4]** forEachNestedBindingName docstring 갱신(fold 로 G5 가 상위집합인 게 의도임을 명시).

  ⚠️ require.context 경로는 **플러그인이 매치를 해석**(context_resolved_paths)해야 채워져 플러그인 없는 통합 테스트로는 라이브 검증 불가. fix 는 emitter.zig 의 주입 경로와 **대칭**(동일 context_resolved_paths→path_to_module→getModule)이라 정확성은 구조적으로 보장.

  ## code-review 반영 (3차)
  - **[0] require.context `__toCommonJS` shadow**: dev 단일번들 require.context codegen 은 대상 wrap_kind 무관하게 매치마다 `(__zntc_modules[id].fn(), __toCommonJS(__zntc_modules[id].exports))` 를 찍어 `__toCommonJS` 를 **항상** 주입한다. names 배열은 `__toCommonJS` 를 esm 에만 넣어 CJS require.context 대상의 `__toCommonJS` shadow 를 놓쳤다 → `via_context` 플래그로 context 자리엔 `__toCommonJS` 항상(·`__toESM` 제외).
  - **[1] 중복 walk 통합**: require.context 대상 열거가 fingerprint 게이트·shadow rename·per-chunk 예약 3곳에 복붙돼 있던 것을 `forEachWrapperImportTarget` **단일 iterator** 로 묶음(드리프트 방지 — 이 레포 단골 루트커즈).

  ## code-review 반영 (4차, 최종)
  - **죽은 방어 가드 제거**: `deconflictConsumerShadows` 진입부의 `.none && synthetic==null` 재검사는 유일 호출 경로인 `forEachWrapperImportTarget`(위 [1] iterator)가 이미 pre-filter 하므로 항상 false → 제거하고 `.none` 판단을 iterator 한 곳으로 통일(통합 목적과 정합). 동작 무변경.

- 4cd691e: 구조분해/객체리터럴 shorthand 의 값 치환이 **프로퍼티 이름까지 바꾸던** 버그와 `undefined` peephole 의 섀도잉 오적용 수정 (#4515).

  shorthand `{x}` 는 노드 **하나**가 프로퍼티 이름(키)이자 값이다. 그런데 파서는 `({x} = o)` 의 `x` 도 늘 `identifier_reference` 로 태그하므로, codegen 이 이걸 그냥 값으로 방출하면 값 치환(mangler rename / 상수 인라인 / `undefined`→`void 0`)이 **키까지 같이** 바꾼다.

  ```js
  {exports}    → {$e}          // CJS 래퍼 안에서 키가 바뀜
  {undefined}  → {void 0}      // SyntaxError
  ```

  치환이 일어날 자리면 longhand(`이름: 값`)로 펼치도록 했다. 자리(값 / 대입대상)는 호출자가 `ShorthandSlot` 으로 알려준다 — 파서에서 태그를 바꾸면 `makeRestExcludeKey` 같은 태그 스위치 소비자들이 조용히 깨진다.

  함께 수정:
  - **패턴 프로퍼티의 computed key 를 semantic 이 방문하지 않았다** — `({[k]: t = d} = o)` 의 `k` 가 읽기 참조로 안 잡혀 rename/DCE 에서 누락됐다.
  - **`undefined` → `void 0` peephole 이 섀도잉된 지역 바인딩에도 발동**했다. 가드가 `sym_id == null` 하나였는데 `sym_id` 는 linking metadata(= 번들 모드)가 있을 때만 채워진다 — transpile 모드엔 metadata 가 없어 **항상 null** 이라 "unbound global" 판정이 무조건 참이었다.

    ```js
    function f(x) {
      let undefined = x;
      return { undefined };
    }
    f(5); // node: {"undefined":5}   zntc(버그): {}   ← 문법 유효, 값만 틀림
    ```

    섀도잉이 없으면 그대로 치환하므로 size 회귀는 없다.

  - `({[k] = 1} = o)` 처럼 computed key 에 default 를 붙인 **invalid 문법을 accept** 하던 것도 거부.

  추가(코드리뷰): **import 바인딩도 섀도잉으로 봐야 한다.** `import { v as undefined }` 의 local 은 별도 `binding_identifier` 노드가 아니라 `import_specifier` 의 오른쪽 자식이고 태그가 `identifier_reference` 다. 그래서 바인딩 스캔이 놓쳤고, 그 local 이름 **자신**이 peephole 을 맞아 `import { v as void 0 }` — **파싱 불가** 산출물이 나왔다. `import undefined from` / `import * as undefined` 도 같다. 또 `targetIdentSafeToEmit` 이 술어를 이름으로 재구현하고 있어 섀도잉 검사를 건너뛰었다 — `Codegen.undefinedPeepholeApplies` 로 위임했다.

- 16f1fda: `--splitting` 에서 CJS/ESM-wrapped **user entry** 모듈이 호출되지 않아 본문이 실행되지 않던 버그 수정 (#4537).

  ## 증상

  entry 가 `require()` 를 써서 `__commonJS` 로 래핑되면(`var require_entry = __commonJS({...})`), `--splitting` 빌드에서 **아무도 `require_entry()` 를 부르지 않아** entry 본문이 통째로 미실행이었다. 빌드 exit 0 · 파싱 통과 · **실행만** 무동작(`node out/entry.js` 가 아무것도 출력 안 함).

  ## 루트커즈

  wrapped entry 호출 emit 이 세 경로의 게이트에 전부 걸려 표준 splitting 에서 어디서도 안 나왔다:
  - `dev_split_chunk` — `reg_split`(iife/umd/amd) 한정 + entry 자신은 skip
  - `preserveModulesWrapperChunk` — `preserve_modules` 한정
  - `reg_split` bootstrap(`__zntc_require`) — iife/umd/amd 한정

  단일번들은 맨 끝에서 `require_X()`/`init_X()` 로 entry 를 실행하고(`emitter.zig`), preserve-modules·reg_split 도 각자 호출하는데, **표준 `--splitting`(esm/cjs, 비-preserve-modules)만** 그 호출을 빠뜨렸다.

  ## 수정

  `chunks.zig` 청크 조립부에 단일번들과 대칭인 호출을 추가 — `!reg_split and !preserve_modules and chunk_is_user_entry` 이고 entry 모듈이 wrapped 이면 body 끝에서 `appendModuleCall` 로 호출. reg_split·preserve-modules 는 각자 담당하므로 게이트로 제외(이중호출 방지, `__commonJS`/`__esm` memoize 라 설령 중복돼도 본문은 1회). CJS-format 청크의 TLA(.esm+top-level await) entry 만 제외(top-level await 불가).

  esbuild/rolldown 은 entry 를 아예 wrap 하지 않고 scope-hoist 인라인 실행하지만, zntc 는 "entry wrap + 호출" 모델(단일번들·preserve-modules·reg_split 전부)이라 그 모델과 일관되게 splitting 도 호출하도록 맞춘 것 — wrap_kind 분류를 바꾸는 광범위 변경(#4522-4538 campaign 전체)을 피한 저위험 root-cause 수정.

  검증: zig 6227/6227 · split-cjs-cross-chunk 19 pass(esm/cjs 가드 2종 추가, 빈 dist 실행 non-vacuous) · 인접 splitting/wrap 145 pass · effect/zod/three --minify byte-identical.

  ## code-review 반영
  - **[3] --minify 변형 추가**: 회귀 가드에 esm/cjs × plain/minify 4종. 호출은 `appendModuleCall` 이 rename_table 로 이름을 풀어 선언측과 일치(minify 래퍼명 `require_entry`→`$c` 축약도 실측 정상). 파일 규약(minify-only 회귀 방지).
  - **[4] TLA 가드 통합**: `wrap_kind==.esm and uses_top_level_await` 술어가 세 entry-invoke 지점(dev_split·reg_split·표준 splitting)에 복붙돼 있던 것을 `isTlaEsmModule` helper 로 단일화(각 지점의 컨텍스트별 await-합법성 게이트는 유지).
  - **[0] known limitation (범위 밖·무회귀)**: wrapped-CJS entry 를 외부에서 `require()` 로 소비하면 exports 가 청크 module.exports 에 노출되지 않는다(호출 반환값 discard). **단일번들 `--format=cjs` 도 동일**(실측 `result=undefined`) — zntc "wrap entry+호출" 모델의 선재 한계이지 이 수정의 회귀가 아니다. `module.exports=require_X()` 확장은 pm 블록이 경고한 손상 위험이 있어 별도 이슈 #4542.
  - **[2] known limitation (범위 밖·무회귀)**: CJS-format + ESM-wrap + top-level await entry 는 top-level await 불가로 침묵 미실행(additive 라 pre-fix 대비 무회귀). esbuild식 async-IIFE 래핑은 별도 기능.

  ## code-review 반영 (2차)
  - **[3] non-vacuity 가드 강화**: `toMatch(/__commonJS|\$c/)` 는 helper 정의·형제 `require_legacy` 래퍼와도 매칭돼 scope-hoist entry 를 진공 통과시켰다. plain 변형에서 entry **자기** 래퍼 `var require_entry =` **선언 + `require_entry();` 호출**을 직접 확인(회귀 시 실패)으로 교체.
  - **[4] multi-chunk 가드**: `.js` 파일 >1 assert 추가(청킹 붕괴 시 진공 방지).
  - **[1] 별도 선재 버그 발견(범위 밖)**: entry(또는 임의 청크)가 raw `require("./x.cjs")` 하고 그 CJS 가 common chunk 에 안착하면, 소비자 청크가 common chunk 를 side-effect import 만 하고 `require_X` 를 **import 도 export 도 안 해** `ReferenceError: require_X is not defined`. **entry 를 미-wrap 시켜 이 수정을 끈 상태에서도 동적 import 된 비-entry 청크가 동일 크래시** → 내 수정과 독립인 #4494/#4522 계열 raw-require 변종. 별도 이슈 #4541.
  - **[2] manualChunks 로 relocate 된 entry(범위 밖)**: entry 모듈을 manual 청크로 옮기면 `chunk_is_user_entry`=false 라 미호출(선재 #4537 하위케이스, 회귀 아님). 리뷰의 "선언/호출 분리 → ReferenceError"는 재현 안 됨(entry 청크 자체가 없어짐). 별도 이슈.

  ## code-review 반영 (3차, 최종)
  - **entry_error_guard parity**: 표준 splitting entry 호출을 `appendModuleCall`→`appendGuardedModuleCall` 로 교체 — 단일번들과 동일하게 `entry_error_guard`(RN/Metro) 활성 시 `__zntc_guarded(require_X)` 로 wrap. guard 비활성(기본)엔 `shouldGuard`=false 라 `appendModuleCall` 로 fallback → **출력 byte-identical**(repro 확인). reg_split/dev_split 은 factory/bootstrap 자체 error 처리라 그대로.
  - **테스트 주석 정정**: minify rename 회귀는 `runNode` 가 non-zero exit 시 throw 하므로 "빈 stdout"이 아니라 thrown error 로 드러남.
    검증: zig 6227/6227 · split/iife/umd/pm/dev/RN(es5-rn) 인접 127 pass · guard-off byte-identical.

- 9a26e88: `--splitting` 에서 **선언이 tree-shake 된 심볼이 청크의 `export {}` 에 남아** node 가 모듈 로드를 거부하던 버그 수정 (#4495).

  ```
  SyntaxError: Export 'extra' is not defined in module
  ```

  크로스-청크 export/import 목록(`chunk.exports_to` / `chunk.imports_from`)은 **스캐너 시점 메타데이터**(`import_bindings` / `export_bindings`)만 보고 만들어졌다. 그런데 그 뒤에 tree-shaker 가 선언을 지우는 경로가 두 가지 있다.
  - **크로스-모듈 const-inline**: `export const extra = 1` 은 소비자 AST 에 리터럴 `1` 로 박히므로 참조가 0 → 선언 statement 가 DCE.
  - **미사용 named import**: `import { unused } from "./barrel"` 를 실제로 안 쓰면 참조가 애초에 0 → 마찬가지로 DCE.

  두 경우 모두 provider 청크는 선언 없이 `export { extra };` 를 내보내고, 소비자 청크는 `import { extra } from "./chunk-X.js"` 를 그대로 유지했다. **빌드 exit 0 + 모든 청크 파싱 통과** 라 산출물 재파싱 게이트로는 잡히지 않고, node 가 모듈을 **링크**할 때 거부한다.

  이제 크로스-청크 심볼 등록 지점(`addCrossChunkSymbol`)이 canonical 선언의 생존 여부를 확인해, DCE 된 심볼은 provider 의 `export {}` 와 소비자의 `import {}` 양쪽에서 함께 빠진다. emitter 가 statement DCE 를 건너뛰는 모듈(래핑 모듈 / `export *` 소스 / 청크 entry + non-minify / tree-shaker 비활성)은 선언이 그대로 남으므로 보수적으로 유지한다.

  번들을 실제로 **실행**하는 스모크 스위트(`split-runtime-smoke`)를 함께 추가했다.

- 8685326: `--splitting` 에서 함수-로컬 `const x` 가 import 가 해석되는 module-level `const x` 를 shadow 할 때, 초기화식이 로컬 자신을 참조하는 **self-TDZ**(`const channels = channels.set(...)`)가 되던 것 수정 (#4563).

  ```js
  // reusable.js:  const channels = new Channels(...); export default channels;   // 싱글톤
  // rgba.js:
  import _channels from './reusable.js';
  const rgba = (r) => {
    const channels = _channels.set({ r }); // 로컬 channels 가 싱글톤 channels 를 shadow
    return channels;
  };
  // 버그(splitting): const channels = channels.set(...) → ReferenceError: Cannot access 'channels' before initialization
  ```

  실제 mermaid 를 `--format=esm`(minify 없이)로 빌드하면 khroma(rgba 등)가 이 위상으로 인라인돼 `channels` self-TDZ 로 `mermaid.render()` 가 크래시했다. (#4560/#4564 로 **minify** 경로는 이미 렌더됐고, 이건 **non-minify** 경로 블로커.)

  ## 근본 원인

  zntc 가 import 참조 `_channels` 를 싱글톤 canonical `channels` 로 해석하면 함수-로컬 `channels` 와 충돌한다. **비-splitting**(글로벌 `computeRenames`)은 `resolveNestedShadowConflicts` 로 이 충돌을 감지해 싱글톤 canonical 을 `channels$1` 로 리네임하는데, **splitting** 의 per-chunk 리네이머(`computeRenamesForModules`)엔 그 패스가 빠져 있었다 → splitting 에서만 로컬이 싱글톤을 가려 self-TDZ.

  ## 수정

  `computeRenamesForModules`(per-chunk)에 `resolveNestedShadowConflicts` 를 추가한다(글로벌 경로와 동일 위치). `only: ?[]const ModuleIndex` 파라미터로 청크 모듈 한정, **target(정의)이 consumer 와 같은 청크일 때만** 리네임.

  `/code-review max` 반영:
  - **preserve-modules(module_to_chunk==null) 제외**: null 이면 `chunkOfModule` 이 전부 `.none` → same-chunk 가드가 `.none != .none`=false 로 fail-open 해 cross-module target 을 over-rename(별도 출력 파일이 원명 export → ReferenceError). preserve-modules 는 import 를 hoisting 안 해 이 shadow 자체가 없으므로 `if (module_to_chunk != null)` 로 skip. same-chunk 가드도 `.none` 이면 skip(isCrossChunkConsumer 와 동형).
  - **nested-binding 캐시를 `calculateRenames` 전 + `defer clearNestedBindingCache()`**: 3 소비처(calculateRenames/resolveNestedShadowConflicts/resolveWrapperConsumerShadows) 공용 O(1), 에러 경로 해제.

  ## 범위 / 후속

  **same-chunk splitting** 한정(mermaid khroma 는 same-chunk 인라인이라 커버). 같은 클래스의 잔여 토폴로지 — (A) cross-chunk splitting(싱글톤이 다른 청크), (B) preserve-modules(import 로컬명 shadow), (C) dev-split override revert — 는 근본이 **cross-chunk/파일경계 네이밍이 소비자 nested binding 미회피**로 별개 처방 필요. 셋 다 #4563 이전부터 있던 pre-existing gap(이 PR 이 회귀시키지 않음) → **#4566** 로 추적.

  ## 검증
  - 실제 mermaid `--format=esm`(non-minify): flowchart/sequence/gantt/class/state/pie/er/journey/git **9종 전부 headless 브라우저 렌더 성공**. 산출물 self-referencing const 0. (minify 경로도 여전히 9종 렌더 — #4560/#4564.)
  - 회귀 가드: `split-runtime-smoke.test.ts` `#4563` — reusable 싱글톤 + import alias + 함수-로컬 동명 구조를 splitting 으로 node 실행(`rgba:10`), self-referencing const 부재 확인. 수정 전 self-TDZ `ReferenceError` 재현.
  - zig 전체 test + 통합 스위트(4268) 무회귀 — per-chunk 리네이머는 모든 splitting 빌드가 타는 코어 경로라 전량 검증.

- e2026d6: `--splitting` 에서 `import * as ns` 의 멤버(`ns.max`)가 **재-export 배럴**을 통해 오고 그 멤버가 다른 lib 와 전역 충돌해 `max$1` 로 deconflict 될 때, 소비자 본문이 bare `max` 로 남아 `ReferenceError` 나던 것 수정 (#4564).

  ```js
  // libA.js:  export const max = (arr) => ...;   // 다른 lib 의 max 와 전역 충돌 → max$1
  // barrel.js: export * from "./libA.js";         // 재-export만 (lodash-es 배럴 위상)
  // diagram.js (lazy):
  import * as _ from './barrel.js';
  export const d = () => _.max([3, 1, 4]); // 버그: ReferenceError: max is not defined
  ```

  실제 mermaid: dagre 가 `import * as _ from "lodash-es"; _.max(...)` 하는데, lodash-es 는 `max` 를 재-export만 하고 `max` 는 d3 등 다른 lib 의 `max` 와 전역 충돌해 `max$1` 로 deconflict → `mermaid.render()` 가 `max is not defined` 로 크래시했다. (#4560 `channel` 을 고친 뒤 드러난 다음 블로커.)

  ## 근본 원인

  `_.max` 는 linker 의 `registerNamespaceRewrites` 가 bare 멤버로 **평탄화**하며 cross-chunk 전역 공개명을 붙여야 하는데, 전역명을 **namespace 소스(`target_mod_idx` = 배럴)** 키로 조회한다. 배럴은 `max` 를 **정의하지 않고 재-export만** 하므로 `(배럴, "max")` 전역명 키가 없다 → miss → `exp.local`(`max`) fallback. 그런데 cross-chunk import 는 **canonical(libA) 기준** 전역명 `max$1` 을 노출한다 → 본문 `max` vs import `max$1` 불일치 → `ReferenceError`. 전역명은 `(canonical_module, export_name)` 키로 등록·소비되는데(import 등록은 체인 끝 canonical 사용) 본문 평탄화만 배럴(중간) 키로 조회해 발산했다.

  ## 수정

  namespace 멤버 전역명 해석을 `crossChunkNsMemberName` 헬퍼로 통합:
  1. **canonical 기준 게이트+조회**: source(배럴) 키 조회가 miss 면 `resolveExportChain(source, member)` 으로 canonical(정의 모듈)을 해석해 **그 키**로 재조회한다(체인 끝 = import 등록과 동일 키). `isCrossChunkConsumer` 게이트도 **각 키의 정의 모듈** 기준 — 배럴이 소비자와 같은 청크여도 정의 모듈이 다른 청크로 split 되면 전역명이 필요하기 때문(import rename 경로 `metadata.zig` 와 canonical 기준으로 일치).
  2. **네 개의 형제 사이트에 모두 적용** (code-review max 반영): main 평탄화 / `allocNamespaceMemberRewriteValue`(init-식 `(init(), member)`) / `buildInlineObjectStr` getter(value-namespace) / `allocNamespaceGetterValue`. 모두 같은 canonical 해석을 쓴다.
  3. **synthetic_named_exports**: canonical 이 컨테이너 export 를 가리키고 실제 멤버는 `synthetic_member` 면 `<global>.<member>` 로 접근(전체 축약 금지).

  ## 검증
  - 실제 mermaid: flowchart/sequence/gantt/class/state/pie/er/journey/git **9종 전부 headless 브라우저 렌더 성공**(`--splitting --minify --format=esm`). 산출물에 bare `max` 잔여 0.
  - 회귀 가드: `split-runtime-smoke.test.ts` 에 `#4564` 실행 가드 — 재-export 배럴 경유 namespace 멤버 + 전역 충돌을 dynamic import 로 node 실행(`5|A:d1 / 9|A:d2 / 2 / 1`) + cross-chunk 구조를 minify-robust 마커(문자열 `"A:"`)로 확인. 수정 전 bare `max` → `ReferenceError` 재현 확인.
  - zig 전체 test + 통합 스위트(4267) 무회귀.

- 8c5b013: `--splitting` 에서 `import * as ns` 의 멤버(`ns.channel`)가 **다른 청크**에 있고 named-import 소비자가 없을 때 cross-chunk 등록이 누락돼 `ReferenceError` 나던 것 수정 (#4560).

  ```js
  // pkg/channel.js:  export const channel = (c, ch) => ...;   // 공통 청크로 분리
  // diagram1.js (lazy):
  import * as k from './pkg/channel.js';
  function fade(c) {
    return k.channel(c, 'r');
  } // 각 다이어그램이 자체 정의(중복)
  export const d1 = () => fade({ r: 1 });
  // entry.js:  Promise.all([import("./diagram1.js"), import("./diagram2.js")])
  // 버그: diagram 청크서 bare `channel` → ReferenceError (mermaid.render() 크래시)
  ```

  ## 근본 원인

  `k.channel` 은 linker(`registerNamespaceRewrites`)가 bare `channel` 로 **평탄화**하는데, direct leaf `import * as k` 의 멤버는 `computeCrossChunkLinks` 의 어느 경로도 소비자 청크 `imports_from` 에 등록하지 않는다. `import_bindings` 루프는 namespace binding 에 canonical 이 없어 skip, consumer-side 루프는 namespace **re-export**(`imported="*"`)만 잡는다. 그리고 그 멤버(`channel`)를 **named-import 로 소비하는 청크가 하나도 없으면**(오직 namespace 멤버 접근만) 아무도 cross-chunk 등록을 트리거하지 않는다 → 소비자 청크서 bare `channel` = 선언 없는 자유 변수 → `ReferenceError`.

  실제 mermaid 에서 각 다이어그램(`flowDiagram-*.mjs` 등)이 `fade` 를 자체 정의하고 그 안에서 공통 청크의 `khroma.channel` 을 namespace 멤버로 부르는데, `channel` 은 오직 namespace 접근으로만 쓰여 lazy 다이어그램 청크에 bare 로 남았고 `mermaid.render()` 가 크래시했다.

  rolldown 은 사용된 심볼의 `canonical_ref` 기반(symbol-usage) 이라 평탄화된 namespace 멤버도 자연히 cross-chunk 에 포함된다. zntc 는 import-binding 기반이라 이 표면을 놓쳤다.

  ## 수정

  `computeCrossChunkLinks` 의 consumer-side namespace 루프 — #4532 증상2 에서 preserve-modules 용으로 넣은 **direct leaf namespace fan-out 브랜치**를 splitting 에도 발화시킨다. `nsReExportTarget` 이 null 인 direct `import * as ns` 이고 dep 가 다른 청크면 `fanOutModuleExports(chunk, dep)` 로 dep 의 export 를 `imports_from`/`exports_to` 에 등록 → 뒤이은 `computeCrossChunkGlobalNames` + provider export + 소비자 import·평탄화 rewrite 가 발화한다.

  게이트: `const ns_fanout_ok = if (preserve_modules) pm_xchunk_naming else true;`
  - **splitting**: 항상 (이 수정).
  - **preserve-modules**: `pm_xchunk_naming`(ESM·non-minify·non-dev) 한정 — #4532 와 동일.
  - CJS dep 은 cjsNs interop 별경로라 제외, `seen_ns_target` 로 같은 dep 반복 DFS dedup.

  ## 범위 / 한계 (code-review max 반영)
  - **dedup 도메인 분리**: fan-out 은 `fanOutModuleExports` 만 하는 **부분 작업**이라, 풀 작업(`markNsCrossChunk`+`ensureSharedNsVar`+ns-객체 등록)을 하는 `linkNamespaceCrossChunk` 와 dedup set(`seen_ns_target`)을 공유하면 안 된다 — 공유 시 fan-out 이 먼저 dep 를 넣어 같은 청크의 뒤이은 `export * as ns`(re-export)·값-사용용 `linkNamespaceCrossChunkOnce` 를 조기 return 시켜 ns 객체 합성이 누락된다. **별도 `seen_ns_fanout` set** 으로 격리(fanOut 은 `seen_static` 으로 멱등이라 이중 호출 안전).
  - **`!dev_mode` 게이트**: splitting 항도 dev 제외(`else !graph.dev_mode`). dev 는 namespace member rewrite 가 wrapped local 을 써 negotiated 전역명 경로를 안 타므로 preserve-modules 게이트(`pm_xchunk_naming` 이 이미 `!dev_mode`)와 동일하게 제외.
  - **과등록(correctness-neutral)**: `linkReExportName` 이 `crossChunkExportIsShaken` 으로 **전역 dead export** 는 거르지만 "이 소비자가 실제 쓰는 멤버" 까지 추리진 않아 dep 의 live export 를 통째로 등록한다 → rolldown 의 per-usage canonical-ref 보다 약간 과등록(mermaid 실측 **~0.08% dead import**, 무해). per-consumer 정밀 등록은 후속.
  - 회귀 가드: `split-runtime-smoke.test.ts` 에 `#4560` 실행 가드 — namespace 멤버가 다른 청크에 있고 named-import 소비자가 없는 구조를 dynamic import 로 node 실행(`d1:2,4 / d2:6,8`). 런타임뿐 아니라 **크로스-청크 경계**(diagram 청크가 `import{channel}from"./chunk-*"`)를 `readFileSync` 로 실제 검증 — 청킹 휴리스틱이 dep 를 복제해 fix 를 우회하면 fail.

- eba909b: `zig build test` 가 seed 에 따라 SIGSEGV 로 죽던 flake 수정.

  `TsconfigCache.clear()` 는 arena 를 reset 하는데, 테스트가 그 **뒤에** clear 이전 결과 슬라이스를 그대로 읽고 있었다 (use-after-free). `retain_capacity` 라 대개는 우연히 살아 읽혀 통과했고, 메모리가 재사용/poison 되는 실행에서만 터졌다.

  프로덕션 코드가 아니라 **테스트 자체의 버그**였지만, `pre-push` 훅이 `zig build test` 를 돌리기 때문에 **clean main 에서도 push 가 막히는** 상태였다.

- 2f6adc9: `new URL("x.worker.js", import.meta.url)` 처럼 `./` 가 없는 worker 지정자도 재작성한다 (#4483).

  `new URL(spec, import.meta.url)` 의 `spec` 은 **URL 상대 참조**다. base 가 모듈 자신의 URL 이므로 `"x.worker.js"` 와 `"./x.worker.js"` 는 같은 파일을 가리킨다. 그런데 지금까지 zntc 는 `./` 가 붙은 것만 재작성하고, `./` 없는 bare 형태는 npm 패키지 이름으로 보고 `node_modules` 를 뒤졌다 → resolve 실패 → 경고만 남기고 원문 그대로 방출 → 해시된 산출물 이름과 어긋나 **런타임 404**.

  ```js
  new Worker(new URL('./dbl.worker.js', import.meta.url)); // → new URL("./dbl.worker-1c4d8b20.js", …) ✅
  new Worker(new URL('dbl.worker.js', import.meta.url)); // → new URL("dbl.worker.js", …) ❌ 404
  ```

  `monaco-editor` 의 `cssMode.js` / `tsMode.js` 등이 정확히 이 형태(`new Worker(new URL("css.worker.js", import.meta.url), { type: "module" })`)를 써서, Monaco 기본 워커 해석에 의존하는 앱이 그대로 깨졌다.

  resolve 레이어에서 worker 지정자가 bare 상대 참조면 `./` 를 붙여 해석한다. `--packages=external` 이 bare worker 지정자를 external **패키지**로 오인하던 부수 버그도 함께 해소된다.
  - 스킴이 있는 절대 URL(`https:` / `data:` / `blob:` / `chrome-extension:`), protocol-relative(`//cdn/w.js`), root-absolute(`/abs.js`) 는 그대로 둔다 — origin 기준 참조라 `./` 를 붙이면 의미가 깨진다.
  - 형제 파일이 없으면 원문 그대로 한 번 더 해석한다 — `new Worker(new URL("monaco-editor/esm/vs/editor/editor.worker.js", import.meta.url))` 같은 **패키지 경로 worker** 가 예전처럼 `node_modules` 로 해석된다 (Vite 도 양쪽을 지원).
  - `--external:x.worker.js` 처럼 사용자가 원문 철자로 건 external 패턴도 그대로 존중한다.

  `/code-review max` 가 첫 구현의 회귀 3건을 잡아내 설계를 바로잡았다.
  - **정규화를 먼저 시도한 게 잘못이었다.** `--alias` / tsconfig `paths` 로 매핑되던 worker 지정자가 같은 이름의 형제 파일에 조용히 가려졌다. → **기존 해석을 먼저 시도하고, 못 찾았을 때만 `./` 를 붙인다.** 기존에 resolve 되던 것은 하나도 바뀌지 않는다.
  - `?worker` 등 query 가 붙은 bare 지정자를 정규화하면 worker 본문이 아니라 **WorkerWrapper 팩토리** 청크가 만들어져 워커가 영영 응답하지 않았다. → query/fragment 가 붙은 지정자는 정규화 대상에서 제외.
  - codegen 이 `new URL(spec, base)` 의 **base 인자를 확인하지 않아**, 같은 문자열을 다른 base 로 쓴 무관한 `new URL("x.worker.js", "https://cdn/")` 까지 worker 청크로 재작성됐다 (scan 단계는 base 를 검사한다). → codegen 도 `import.meta.url` 인지 확인.

  함께 고친 것:
  - `--packages=external` 의 "bare = npm 패키지" 자동 규칙을 worker 에는 적용하지 않는다 (사용자가 명시한 `--external:` 패턴은 그대로 존중).
  - external 로 분류된 worker 가 UMD/AMD **의존성 배열**에 딸려 들어가 AMD 로더가 워커 스크립트를 메인 번들의 모듈 의존성으로 실행하려 들던 문제 (`.css_url` 과 같은 carve-out 적용).

- f115678: 주입된 래퍼 참조(`require_x()`)가 **소비자의 스코프 바인딩**에 가려져 무성 TypeError 가 나던 것 수정 (#4533).

  ```js
  function load() {
    function require_legacy() {
      return 'SHADOW';
    } // 소비자의 바인딩
    return require('./legacy.cjs').foo(); // → require_legacy().foo() → 가려짐
  }
  ```

  `require("./legacy.cjs")` 는 emit 시 그 자리에서 `require_legacy()` 로 재작성되는데, 그 지점 스코프 체인에 동명 바인딩이 있으면 그게 래퍼를 가린다 → `require_legacy(...).foo is not a function`. 빌드 exit 0 · 파싱 통과 · **실행만** 실패.

  ## 처방 (esbuild/rolldown 방식)

  **가리는 사용자 바인딩을 리네임**한다 — 래퍼 이름은 절대 안 건드린다. 래퍼 이름은 cross-chunk 전역명·preserve-modules 공개 export·mangler 등 **여러 서브시스템이 공유**하는 값이라 그걸 바꾸면 파급이 크다(래퍼를 리네임하는 접근은 cross-chunk desync / preserve-modules export 불일치 / mangler 무효화를 연쇄로 낳았다). 소비자의 지역 바인딩은 그 모듈 안에서만 참조되므로 리네임이 **로컬**하다.
  - `Linker.resolveWrapperConsumerShadows` — 각 소비자의 `import_records` 로 참조하는 래퍼 이름을 모아, 소비자 스코프(중첩; CJS 소비자는 클로저 안이라 scope 0 포함)에서 동명 바인딩을 찾아 `rename_table` 로 개명(`require_legacy$1`). `findAvailableCandidate` 로 owner/reserved/canonical/기존 중첩바인딩과 안 겹치는 이름 선택.
  - `buildMetadataForAst` 에 nested(scope 1+) rename 반영 추가 — module-scope self-rename 루프는 `scope_maps[0]` 만 봤다. **non-minify 전용**: minify 는 mangler(Phase B)가 nested 를 담당하고 scope-aware 라 shadow 를 자연히 피한다.
  - 단일 번들 / code-splitting(`computeRenamesForModules`) 양 경로에 배선.

  ## 곁다리로 닫히는 것
  - **#4530**(래퍼 vs 사용자 **top-level** 심볼): main 의 `reserved_globals` 예약이 그대로 담당(이 PR 은 안 건드림).
  - **#4536**(asset/disabled 래퍼): 리네임 대상이 래퍼가 아니라 **소비자 바인딩**이라 래퍼에 심볼 테이블이 없어도 커버된다 — `wrapper_name_synthetic` 도 매칭 대상에 포함.

  정본 대조: node / esbuild / rspack / **rolldown** 전부 이 방식(소비자 바인딩 리네임). effect/zod/three `--minify` byte-identical(size 0).

  ## code-review 반영 (2차)
  - 개명 후보가 CJS 소비자의 **scope-0(클로저 지역) 바인딩**과도 안 겹치게 `pickConsumerShadowName` 추가(`findAvailableCandidate` 는 scope 1+ 만 봄 → `require_legacy$1` 이 이미 있으면 거기 개명하던 재선언 결함).
  - 주입 이름 집합에 런타임 헬퍼 `__toCommonJS`/`__toESM` 포함(ESM-wrap interop `(init_x(), __toCommonJS(exports_x))`).
  - **minify 는 pass 전체 skip** — mangler 가 모든 바인딩을 유일명으로 개명해 섀도가 원천 불가(검증됨). non-minify 만 metadata nested 스캔.
  - `captureRenamesToPending` 에 nested(scope 1+) rename 의 `declaration_span` 재매칭 추가 — AST 변형(const-materialize) 후에도 소비자 shadow-rename 이 살아남게(방어적: module-scope rename 도 있는 소비자가 변형될 때만 발동).

  ## code-review 반영 (3차) + 범위
  - **[3] splitting**: per-chunk 경로(`computeRenamesForModules`)의 `reserved_globals` 가 wrapper 이름·global_identifiers 를 안 예약해 형제 래퍼(`require_x$1`)와 겹치는 후보를 고르던 것 수정 — collectReservedGlobals 와 동일 예약.
  - **[2] incremental carryover**: `captureRenamesToPending` 이 scope 0/nested 동명 시 nested rename 을 scope-0 심볼에 오귀속하던 것 수정(old 심볼이 실제 module-scope 일 때만 그 경로).

  ⚠️ **범위(#4538 epic 로 분리)**: 아래 **드문 edge** 는 이 PR 범위 밖 — cold 공통 케이스는 유지되고 main 대비 regression 아님.
  - 런타임 헬퍼(`__toESM`/`__toCommonJS`, `--minify-whitespace` 의 `$tE`/`$tC`)를 지역 변수로 shadow (사용자가 그렇게 이름 짓는 건 사실상 없음).
  - `require.context` 로 도달하는 래퍼.
  - HMR/incremental warm 재빌드에서 CJS scope-0 shadow 를 **나중에** 추가할 때 stale reuse (dev-only).

  ## code-review 반영 (4차, 수렴)
  - **[0] eval/`with` 가드**: 소비자 스코프에 direct `eval`/`with` 가 있으면(=`blocksMangling()`) 개명하지 않는다 — 그 안의 동적 조회가 바인딩을 **이름 문자열**로 참조할 수 있어 리네임이 그걸 깬다. zntc mangler 도 같은 이유로 그런 모듈을 skip(#1258), esbuild 도 direct-eval 스코프를 deopt. (⚠️ eval+shadow 동시 케이스의 잔여 shadow 는 근본적으로 해결 불가한 엣지 — esbuild 도 동일하게 둔다.)
  - **[1] per-chunk 예약 축소**: 전 모듈 래퍼를 예약하던 것을 **이 청크가 실제 import 하는 래퍼**만으로 좁힘 — 무관한 다른 청크의 동명 사용자 심볼이 불필요하게 리네임돼 content-hash 파일명이 흔들리던 것 방지.
  - **[perf]** metadata nested 스캔을 `has_nonminify_nested_shadow`(scope 1+ 개명이 실제로 있을 때만 true)로 게이트 — 섀도 없는 절대다수 빌드에서 O(전 모듈 nested 바인딩) 스캔 제거.

  ## code-review 반영 (5차, 수렴)
  - **[2] splitting 선언측 #4530**: per-chunk reserved 를 참조측(import 하는 래퍼)뿐 아니라 **선언측**(이 청크에 놓이는 wrapped 모듈 자신의 래퍼)까지 예약 — 래퍼 선언(`var require_X=__commonJS`)과 동명인 co-chunk 사용자 top-level 이 중복 선언되던 것(main 의 splitting #4530 갭) 수정.
  - **[perf]** metadata nested 스캔 게이트를 전역 bool → **개명된 모듈 index 집합**으로 — 스캔이 영향 모듈에만 비례.
  - **[cleanup]** 래퍼 예약을 `reserveWrapperNames(module)` 단일 헬퍼로(collectReservedGlobals + per-chunk 공유). 코드 주석의 외부 출처 표기 제거(컨벤션).

  ⚠️ **알려진 HMR perf**(#4538): nested shadow-rename 이 있으면 HMR rename-reuse 스냅샷이 폐기돼 warm 재빌드가 full 재계산으로 떨어진다(정확성 유지, shadow 있는 프로젝트만). symbolLocalName 이 nested SymbolID 를 못 역매핑하기 때문 — reuse 를 nested rename 까지 확장하는 건 #4538.

  ## code-review 반영 (6차, 수렴 — correctness 잔여 0)
  - **[0] --minify-whitespace 헬퍼명**: interop 헬퍼 shadow 매칭에 축약명(`$tE`/`$tC`, NAMES.TOESM_MIN/TOCOMMONJS_MIN)도 추가 — emit 은 `--minify-whitespace` 에서 축약명을 쓰는데 full 이름만 매칭해 그 조합에서만 nested 헬퍼 shadow 를 놓치던 것 수정. names 배열↔reserveWrapperNames 동기화 주석 추가.

- 07dd074: 생성된 **래퍼 심볼**이 사용자 top-level 심볼과 deconflict 되지 않아 **파싱 불가** 산출물이 나오던 것 수정 (#4530).

  ```js
  // entry.js
  function require_legacy() {
    return 'USER';
  } // ← 사용자 심볼
  import d from './legacy.cjs';
  ```

  방출:

  ```js
  var require_legacy = __commonJS({ ... });     // ← emitter 가 찍은 래퍼
  function require_legacy(){ return "USER"; }   // ← 사용자 코드
  // → SyntaxError: Identifier 'require_legacy' has already been declared
  ```

  **단일 번들에서도** 재현된다 — 번들 스코프에 모든 모듈의 top-level 이 호이스팅되기 때문이다.

  근본 원인: 래퍼 심볼(`extendSymbol`)은 `scope_id = .none` 으로 만들어져 **`scope_maps` 에 들어가지 않는다** → linker 의 rename 풀(`name_to_owners`)이 **못 본다**. 그래서 사용자 심볼과 이름이 겹쳐도 아무도 못 막았다. CJS 의 `require_X` 뿐 아니라 ESM-wrap 의 `init_X` / `exports_X` 도 같았다.

  처방: 래퍼 이름을 linker 의 **`reserved_globals` 에 예약**한다 → 충돌하는 **사용자 심볼**이 리네임된다.

  ⚠️ **래퍼 쪽 이름을 바꾸는 방식으로 풀면 안 된다.** graph finalize 의 `used_names` 와 linker 의 `$N` 할당기는 **서로를 못 보는 두 개의 독립 풀**이라, 한 단계 위에서 다시 충돌한다(양쪽이 각각 `require_legacy$2` 를 발급). 예약해서 사용자 심볼을 리네임시키면 할당기가 **하나로 모인다**. 부수 효과로:
  - 래퍼가 자연스러운 이름을 유지 → size 회귀 0 (effect/zod/three `--minify` byte-identical).
  - `computeRenames` 는 **매 빌드 실행**되므로 **watch/incremental 재빌드**도 커버된다 (래퍼 이름은 한 번 정해지면 캐시되므로, finalize 쪽 seed 는 warm 에서 아예 발동하지 않았다).

## 0.1.3

### Patch Changes

- c608d1b: 동명 basename 자산의 `require_X` 래퍼 이름이 충돌해 **다른 자산의 URL 을 돌려주던** 버그 수정 (#4475).

  ```js
  import x from './a/logo.png'; // 내용이 서로 다른 파일
  import y from './b/logo.png';
  console.log(x, y);
  // 전: ./logo-efdc71e4.png ./logo-efdc71e4.png   ← 둘 다 같은 URL
  // 후: ./logo-22fcfd0d.png ./logo-efdc71e4.png
  ```

  자산 파일은 둘 다 올바른 해시로 방출되는데, 번들 JS 가 `var require_logo` 를 **두 번 선언**해서 두 번째가 첫 번째를 가렸다. 결과적으로 `a/logo.png` 는 번들에서 도달 불가능해지고 `x` 가 `b/logo.png` 의 URL 을 받았다 — 빌드는 성공하는 조용한 오컴파일.

  근본 원인: `registerWrapperSymbols` 가 래퍼 이름을 `uniqueName()` 으로 deconflict 하는데, 그 앞에 `if (m.semantic) |*s| s else continue` 가드가 있다. asset 모듈은 JS 파싱을 거치지 않아 `semantic` 이 null 이라 **등록을 통째로 건너뛰었고**, emit 은 basename 기반 fallback(`makeRequireVarName`)으로 떨어졌다. 그 fallback 은 충돌을 모른다.

  semantic 이 없어도 이름 deconflict 는 할 수 있으므로 전용 슬롯(`Module.wrapper_name_synthetic`)에 담는다. `disabled` / `optional-missing` 모듈도 같은 fallback 을 타고 있었으므로 함께 보호된다.

- b0d6898: class static block 을 소스 원문 복사가 아니라 AST 로 출력한다 (#4468).

  `emitStaticBlock` 이 non-minify 경로에서 `writeNodeSpan` 으로 **소스 바이트를 그대로 복사**하고 있었다. 그래서 static block 안에서만 AST 에 가해진 변형이 통째로 유실됐다 — 조용한 오컴파일.

  ### 유실되던 것들
  - **deconflict rename**: `class Node` 가 `Node$1` 로 rename 돼도 블록 안의 자기참조 `new Node(...)` 는 옛 이름으로 남았다. 번들에 `Node` 선언이 없으니 그 참조는 **전역 바인딩을 탈취**한다 — 브라우저에서 `new Node()` 는 DOM `Node` 를 잡아 `TypeError: Illegal constructor` 로 죽는다. `monaco-editor` 의 `vs/base/common/linkedList.js` 가 정확히 이 패턴이라, `zntc build` 로 번들한 monaco 는 **에디터가 아예 뜨지 않았다**.
  - **TypeScript strip**: `static { getX = (obj: C) => obj.#x; }` 의 타입 주석 `: C` 가 그대로 남아 **문법적으로 깨진 JS** 가 나왔다.
  - **`--define` 치환**: `static { this.mode = __MODE__; }` 의 `__MODE__` 가 그대로 남아 런타임 `ReferenceError`.
  - 주석이 클래스 밖으로 중복 출력되고, 들여쓰기가 원본 소스 것과 codegen 것으로 뒤섞였다.

  minify 경로는 이미 AST 로 출력하고 있었고 그쪽은 정상이었다 — 즉 AST 출력은 이미 검증된 경로였고, 원문 복사 지름길만 그걸 건너뛰고 있었다. 그 지름길을 제거했다.

  ### 출력 변화

  static block 이 다른 블록과 동일하게 포맷된다. `minify_syntax` 가 꺼진 상태에서는 statement 종결 `;` 가 붙는다 (다른 모든 블록과 같은 규칙).

  ```js
  // 이전 (소스 원문 복사 — 들여쓰기가 뒤섞임)
  class C {
    static {
      const a = 1;
    }
  }

  // 이후 (AST 출력)
  class C {
    static {
      const a = 1;
    }
  }
  ```

- b91fc85: CSS `url()` 로 참조된 자산을 방출하고 url 을 재작성한다 (#4466).

  지금까지 CSS 본문의 `url(./font.ttf)` 는 완전히 무시됐다 — 자산이 `dist` 에 나오지 않고 CSS 는 원문 경로를 그대로 들고 있어 런타임 404 였다 (dangling 참조). `monaco-editor` 를 번들하면 `codicon.ttf` 가 빠져 에디터 아이콘이 전부 깨지는 식이다.

  이제 `url()` / `image-set()` 참조를 JS `import` 자산과 동일하게 해시 방출 + url 재작성한다.
  - **적용 대상**: `@font-face { src: url(...) }`, `background`/`background-image`, `border-image`, `cursor`, `mask-image`, `list-style-image`, CSS 커스텀 속성, `image-set()` / `-webkit-image-set()`.
  - **suffix 보존**: `url(./f.eot?#iefix)` → `url("./f-a1b2c3d4.eot?#iefix")` (IE9 훅), `url(./i.svg#icon)` 의 fragment 유지.
  - **손대지 않는 것**: `url(#gradient)` (SVG filter/gradient 참조 — 파일이 아니다), `url(/abs.png)` (public 디렉토리 규약), `url(https://…)` / `url(//cdn…)` / `url(data:…)` / `url(blob:…)`.
  - **확장자 무관**: `url()` 대상은 기본 확장자 테이블에 없어도(`.cur` 등) 파일 자산으로 처리한다 — 하드 에러로 빌드를 세우지 않는다.
  - **해석 실패 시 경고 후 원문 유지** — 빌드를 세우지 않는다. 배포 스크립트가 나중에 채워 넣는 자산이 흔하기 때문.
  - suffix 가 붙은 참조(`#icon` / `?#iefix`)의 대상은 인라인하지 않는다 — data URL 뒤엔 suffix 를 붙일 자리가 없다. 작은 SVG 스프라이트도 파일로 방출된다.
  - JS 와 CSS 가 같은 자산을 참조하면 파일 하나로 dedup 되고, CSS 에서만 참조된 자산은 JS 번들에 죽은 `__commonJS` 래퍼로 실리지 않는다.
  - `zntc dev` 도 방출 자산을 서빙한다 (예전엔 dev 에서만 404). 자산은 **메모리에서** 서빙 — 번들 산출물을 소스 디렉토리에 쓰지 않는다.

  ### 기본 asset 로더

  폰트/이미지/미디어 확장자에 기본 `.file` 로더가 붙는다 — 예전엔 전부 `No loader is configured` 에러였다 (Vite/rspack parity).
  - 이미지 `.png .jpg .jpeg .jfif .pjpeg .pjp .gif .svg .ico .webp .avif .bmp`
  - 폰트 `.woff .woff2 .eot .ttf .otf`
  - 미디어 `.mp4 .webm .ogg .mp3 .wav .flac .aac .opus .mov .m4a .vtt`
  - 기타 `.webmanifest .pdf`

  목록 밖의 확장자는 여전히 `--loader` 명시가 필요하다. `zntc build` / `zntc dev` 도 이제 `--loader:.ext=type` / `--asset-names` / `--asset-inline-limit` 을 받는다 (예전엔 `unknown option` 으로 거부).

  ### `--asset-inline-limit` (신규, 기본 4096)

  이 크기 이하의 자산은 별도 파일 대신 data URL 로 인라인한다 (Vite `assetsInlineLimit` 상당). `0` 이면 항상 파일로 방출. JS API / config 키는 `assetInlineLimit`.

  확장자 기본 테이블로 `.file` 이 된 자산에만 적용된다 — `--loader:.png=file` 처럼 **명시** 지정한 로더, `copy` 로더, RN asset-registry 모드는 인라인하지 않는다.

  ### 동작 변화 (기존 사용자와 호환)
  - 알려진 이미지/폰트/미디어 확장자를 `--loader` 없이 import 하면, 예전엔 **빌드 에러**였지만 이제 성공한다 (4KB 이하는 data URL, 초과는 해시 파일). 에러가 성공으로 바뀌는 것이라 깨질 코드가 없다.
  - `--loader:.png=file` 처럼 로더를 **명시**한 설정은 인라인 대상에서 제외돼 기존 출력이 그대로 유지된다.
  - CSS `url()` 의 상대 경로가 재작성된다. 이전엔 자산이 방출되지 않아 런타임 404 였으므로 그 출력에 의존하던 동작은 존재할 수 없었다. 다만 출력 CSS 의 `url()` 을 문자열로 비교하는 스냅샷 테스트가 있다면 갱신이 필요하다.

- 872bf64: `--jsx=preserve` 가 JSX 를 소스 원문 복사가 아니라 AST 로 출력한다 (#4470).

  preserve 모드는 JSX 를 변환하지 않고 downstream tool 에 위임한다. 그런데 그 "그대로" 를 **소스 span 통째 복사**로 구현하고 있어서, JSX 안에서만 AST 변형이 전부 무시됐다.

  ### 고쳐진 것

  **1. 번들 deconflict rename 누수 → `ReferenceError`**

  ```jsx
  import { Widget as A } from './a.jsx';
  export const q = <A.Panel />;
  ```

  scope hoisting 후 실제 심볼은 `Widget` 인데 태그는 `A` 를 그대로 들고 있었다. 번들에 `A` 선언이 없으므로 downstream 변환 결과는 `ReferenceError: A is not defined`. 이제 `<Widget.Panel />` 로 나간다.

  **2. JSX 안의 TypeScript 어노테이션 미strip**

  `<Foo prop={value as Type} />` 의 `as Type` 이 남아 JS 로 파싱 불가였다. (기존 코드가 "알려진 제약" 으로 주석에 명시해 두던 항목.)

  **3. `--define` 치환 미적용**

  `<Foo x={__MODE__} />` 의 `__MODE__` 가 그대로 남았다.

  **4. 깨진 JSX 출력**

  transformer 가 element/fragment 는 `shouldLowerJsx()`(preserve 존중)로, 자식(expression container / text / spread)은 `jsx_transform` 으로 게이트해서 **preserve 모드인데 자식만 lowering** 됐다. 그 결과 `<div>{x}</div>` 가 `<div>"..."x</div>` 처럼 텍스트에 따옴표가 붙고 중괄호가 사라진 채로 나갔다. 두 게이트를 통일했다.

  ### 안전 장치
  - **속성 이름은 절대 rename 되지 않는다.** semantic analyzer 가 `jsx_attribute` 의 value 만 방문하고 name 은 방문하지 않으므로 심볼이 붙을 수 없고, codegen 도 name 을 원문 경로로 낸다.
  - **원본 소스의 attribute string 은 원문 보존.** JSX attribute string 은 JS string 과 escaping 규칙이 다르다(backslash escape 없음, HTML entity 사용) — `c="a&amp;b"` 가 그대로 나간다.
  - **합성된 string 은 `{}` 로 감싼다.** `--define` 치환 결과처럼 따옴표가 든 값을 attribute string 자리에 그대로 내면 `d="a\"b"` 가 되는데 JSX 는 그 백슬래시를 escape 로 읽지 않는다. `d={"a\"b"}` 로 낸다.

- f91a98b: minify 시 `if (c) { ({a} = o); g(); }` 를 콤마 시퀀스로 접을 때 **필수 괄호가 사라지던** 버그 수정 (#4472).

  `--minify`(= `minify_whitespace` + `minify_syntax`)는 블록 안의 expression statement 들을 `if(c) a,b;` 처럼 콤마 시퀀스로 접는다. 이 경로가 statement-start 를 표시하지 않아, 시퀀스 **첫 원소**가 object destructuring 할당이면 괄호가 빠졌다:

  ```js
  // 입력
  if (href) { ({ href, dimensions } = cleanUrl(href)); out.push(href); }

  // 잘못된 출력
  if(n){href:n,dimensions:r}=t(n),i.push(n);
  //    ^ 브라우저는 `{` 를 블록으로, `href:` 를 라벨로 읽는다 → SyntaxError

  // 고쳐진 출력
  if(n)({href:n,dimensions:r}=t(n)),i.push(n);
  ```

  **빌드는 exit 0 으로 성공하는데 산출물이 런타임에 죽는** silent miscompile 이었다 — `monaco-editor`(marked 의 image 렌더러)를 번들하면 `SyntaxError: Unexpected token ':'` 로 페이지 전체가 실행되지 않았다.

  단일 문장 본문(`if (c) ({a} = o);`)은 `emitExpressionStatement` 를 타서 정상이었고, 여러 문장을 접는 경로만 그 마킹을 건너뛰고 있었다. object literal 선두(`({}).toString()`)도 같은 원인으로 깨졌고 함께 고쳐진다. 배열 구조분해(`[a,b] = arr`)는 `[` 가 블록으로 오파싱되지 않으므로 괄호가 붙지 않는다.

- 1f92385: Vite 식 query-suffix import 지원 — `?raw` / `?url` / `?inline` / `?worker` (#4467).

  Vite 생태계 문서·레시피가 널리 쓰는 관용구인데 zntc 가 resolve 하지 못해 `ZNTC0100 Cannot resolve module` 이 났다. 라이브러리 문서 다수가 이 형태를 전제해서 마이그레이션 마찰이 됐다.

  | suffix          | 동작                                                                                                                                                       |
  | --------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------- |
  | `?raw`          | 파일 내용을 문자열로 인라인 (`text` 로더)                                                                                                                  |
  | `?url`          | 자산으로 방출하고 URL 문자열을 export. **`--asset-inline-limit` 을 무시**한다 — 사용자가 URL 을 명시 요청한 것이므로 작은 파일도 data URL 로 바뀌지 않는다 |
  | `?inline`       | data URL 로 인라인 (`dataurl` 로더). 크기와 무관하게 항상 인라인                                                                                           |
  | `?worker`       | Worker 생성 함수를 default export — `new W()` 로 Worker 를 만든다                                                                                          |
  | `?sharedworker` | SharedWorker 생성 함수를 default export                                                                                                                    |

  ```js
  import txt from './data.txt?raw'; // "hello raw content"
  import u from './icon.png?url'; // "./icon-a1b2c3d4.png"
  import i from './icon.png?inline'; // "data:image/png;base64,..."
  import W from './x.worker.js?worker';
  const w = new W();
  ```

  같은 파일도 query 마다 다른 모듈이다 (`x.png` 는 자산, `x.png?raw` 는 문자열).

  `?worker` 는 새 인프라를 만들지 않고 **표준 worker 패턴을 합성**해 기존 기계를 재사용한다:

  ```js
  export default function WorkerWrapper(options) {
    return new Worker(new URL('./x.worker.js', import.meta.url), options);
  }
  ```

  `{ type: "module" }` 을 붙이지 **않는다.** zntc 는 worker entry 를 항상 classic script(IIFE)로 방출하므로, module worker 로 로드하면 strict mode / `importScripts` 부재 같은 다른 semantics 가 걸려 classic 번들이 터질 수 있다. Vite 도 worker 출력이 `es` 일 때만 붙인다.

  `?vue&type=style&lang.css` 같은 **알려지지 않은 query 는 건드리지 않는다** — 그쪽은 플러그인이 가상 경로로 처리하는 기존 관용구다.

## 0.1.2

### Patch Changes

- ab2c450: 내부 실험 기능(MCP) 정리 — 0.1.1 이후 개발 중 추가됐던 미동작 MCP epic(`zntc mcp` / `/mcp` endpoint / `mcpStdioServe` 등) 제거. 게시본(0.1.0/0.1.1)에 포함된 적 없어 사용자 영향 없음.
