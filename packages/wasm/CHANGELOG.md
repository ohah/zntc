# @zntc/wasm

## 0.2.0

### Minor Changes

- f25afd4: Without a format, the extension of the output file decides: `-o out.cjs` is written as CommonJS and `-o out.mjs` as an ES module, also with `--out-extension`, `outfile` of `build()` and the new option `outfile` of `transpile()`. `out.cjs` had `import` statements before and could not run. A format that does not fit the extension gives a warning. Transpiling a file with a top-level `await` to CommonJS is an error now instead of a file that Node cannot parse. The native command line uses `format` of `zntc.config.json` for bundles, too.
- 77284f1: Read JSX text and attributes as TypeScript and Babel do.
  - Spaces next to a value no longer disappear: `{first} {last}` lost its space, and in text over several lines `Hello {name}, you` became `HelloAnn, you`.
  - `title="a &amp; b"` is decoded, a backslash in an attribute is a backslash, and an attribute may contain line breaks, which used to end in a syntax error.
  - An element may be the value of an attribute without braces: `icon=<Star />`.

- 3e4942b: Stop with an explanation when `splitting` is used with `platform: "react-native"`. React Native loads one file, so the other files of such a build were never loaded. `import()` works without `splitting`: the module is in the bundle and runs when `import()` is called. `format: "iife"` can still be split, for apps that load further files with code of their own.

### Patch Changes

- c1a2f9c: Give `import.meta.url` a value in CommonJS, UMD, AMD and IIFE output for the browser and for `platform: "neutral"`. It was an empty string, so `new URL(name, import.meta.url)` and `createRequire(import.meta.url)` threw an error. It is now the address of the script, as it already was for workers, and the address of the file when Node loads a CommonJS or UMD output. This also holds for one file (`zntc file.js --format=cjs`, `transpile()`).
- fa2207b: Keep the arguments of an unused call that is marked with `/* @__PURE__ */` valid. `make(...list)` left `...list` as a statement, which is a syntax error. With `minifySyntax` alone the comment stayed in front of an argument (`/* @__PURE__ */ effect()`), so the next bundler dropped that call. The mark is written once now, not twice, and only in front of its own call.
- 25a4e73: Accept `await` in an async arrow function inside of a static block: `static { (async () => { await ready; })(); }`. It was refused for every target. The block itself still may not use it.
- 3c75a5a: Keep the name of a class for its static fields when one file is minified with `keepNames` (`transpile()`, `zntc file.js`). `static id = this.name` saw the short name, because the real one came back only behind the class. Bundles were right.
- 1a23c32: Keep the value of an arrow function that starts with a comment of several lines when it becomes a normal function (`--target=es5`). `return` was followed by a line break, so the function returned undefined.
- ed1e639: Give CommonJS files their `__filename` and `__dirname` in ES modules for Node. A bundle with `platform: "node"` and `format: "esm"` that contained, for example, `typescript` stopped with "\_\_filename is not defined in ES module scope". The names are now `import.meta.filename` and `import.meta.dirname`, the path of the output file, as in the `cjs` format.
- 66b0f1f: Bundle files whose path is put together from constants: `require('./a' + '.js')`, `import('./a' + '.js')` and templates without a value, as esbuild, Rolldown, webpack and Rspack do. The call stayed as it was and failed where the bundle ran. With `minify` it could become an import later on, and a missing file inside of `try` then stopped the build.
- 9fbefd5: Build `{ method() { return (a = b?.c) => a; } }` for ES5 again. An arrow function or a class inside of an object method could not have a default value with `?.`, `??` or a pattern: the build ended with "invalid transform semantic edit".
- 93ead4e: Build arrow functions with a default value, such as `(b = x) => b`, in loops of async functions and generators for React Native: `for (const x of list) { items.map((b = x) => b); await next(); }` was refused.
- 03c831e: Leave the name of a class field alone when a `define` has the same name. `class A { static __DEV__ = 1 }` with `--define:__DEV__=false` became `static false = 1`.
- ab03f48: Compile `for await (const item of source())` in an async generator for ES2015 to ES2017 when the part behind `of` reads a name that no file declares, such as `Symbol` or `fetch`. The file was refused with ZNTC0300 or `TransformError`.
- 147297d: Give a function in the head of a `for (let …)` loop the variables of its own iteration in ES5 and React Native output, as one in the body has them. `for (let i = 0; i < 2; list.push(() => i), i++)` gave every function the last value. The same goes for functions in the pattern of `for (const [a, get = () => a] of list)`, for ES5 output of `for (const [a] in object)` with a function in the body, and for loops inside of loops.
- 1947c54: ESM이 아닌 출력에서 `import.meta.hot.accept()`처럼 `import.meta`로 시작하는 문장이 문법 오류가 되던 문제와, `() => import.meta`가 `undefined`를 돌려주던 문제를 고쳤습니다. React Native 번들은 이런 파일이 하나만 있어도 실행되지 않았습니다.
- 7a53966: Do not take a call for an import when the file has a `require` of its own. Files made by Browserify contain `function (require, module, exports) { require('./x') }`. The build failed because it could not find `./x`, or the bundle contained another file with that name.
- 0fa76f3: Give CommonJS files the `require` that they ask for. `typeof require` in such a file is now `"function"` in every output format, as in webpack and Rspack. A browser has no `require`, so UMD files took the wrong path there: `import 'moment/locale/ko'` stopped with "Cannot read properties of undefined". `typeof module`, `typeof exports` and `typeof define` are known, too, so minified output no longer contains the unused half of a UMD header, and a page with an AMD loader no longer takes the packages out of the bundle. A `require` that is used as a value, or called with a computed path, throws `MODULE_NOT_FOUND` where there is none, and works in ES modules for Node.
- 86da64d: Keep the names of methods and fields when bundles are minified. A method, getter or field called `module` or `exports` in a CommonJS file got the short name of the wrapper's parameter, so nobody could call it. One called `undefined` became `void 0() {}`, and the bundle was a syntax error.
- cb314e4: Keep the `?.` of `super.method?.()` in React Native output. It called the method in any case and threw a TypeError when the parent class does not have it.
- 8c470b8: Keep a single file for older targets working when it has a variable of its own with the name of a global. `const Array = 2; [...list, ...more]` for ES5 stopped with "Array.isArray is not a function", because the helper at the top of the file read that variable. It is written as `Array$1` now, and an export keeps its name.
- 1e224c1: Write static class fields with a plain value without a function around it. `static size = 1` became `Foo.size = (function() { "use strict"; return 1; })()` for targets below ES2022 and with `useDefineForClassFields: false`; it is `Foo.size = 1` now. An unused object whose computed keys are read from another object also leaves bundles for ES5.
- 6f65465: Wrap React Native bundles in a function unless `format` is set. Their top-level variables were global: an `import ErrorUtils` inside React Native replaced the global of the same name, and apps stopped before the first screen. Code that read a variable of the bundle as a global has to assign it to `globalThis`, and a library whose exports another tool reads needs `format: 'esm'`. Bundles of any size work: Hermes accepts at most 65,536 variables in a function, and the variables above that number are declared in a function around it.
- 4c7fe12: Compile private methods that call themselves and use the name of their class (`class Tree { #walk() { this.#walk(); new Tree(); } }`). Targets below ES2022 and React Native refused the file with `TransformError` or ZNTC0300.
- 7c2cf58: Run the main part of a CommonJS program that is bundled for Node. `if (require.main === module) start()` was never true in a bundle, so a command written like this did nothing. It is now true when Node starts the bundle, with `--format=cjs` and `--format=esm` (there it needs `import.meta.main`: Node 24.2, Bun or Deno), and false in the files that the program loads. With `--preserve-modules` it stays false.
- 7ab8c5d: Write smaller classes for ES5 and React Native. The methods and accessors of a class are properties of one object, `__classMethods(C.prototype, { a: function () {}, get b() {} })`, instead of a call of `Object.defineProperty` for each. They also stand in the order of the source now: of `get a() {}` and `a() {}` in one class the later one counts, and `Reflect.ownKeys(C.prototype)` gives the same order as in Node.
- 4a81f73: Write shorter ES5. Template strings use `"".concat(value)` instead of a helper for every value, the properties behind a spread are copied with one call instead of one for each, and `const [a, b] = useState()` reads both values at once where nobody can see a difference. The texts of the helpers are half as long. In 151 packages the helpers shrink from 783 KB to 485 KB, and code for ES5 by 2.6 percent. Results and the order of calls stay as in the source; the getter of a half accessor behind a spread is no longer lost.
- f0c759f: `transpile(code, { format: "cjs" })` and `zntc file.ts --format=cjs` keep what the file means. A default export next to named exports no longer drops the names, exported values that change are seen by the importer, imports run before the code, `export *` leaves the default and own names alone, `export * as ns` and `export { x as "a-b" }` work, and imported names are read at every use. A file with `import` or `export` is marked with `__esModule`, and a default import of a package with that mark is its default. `import x from "pkg"` of other packages is `module.exports`. TypeScript's `"esModuleInterop": false` in `tsconfig.json` turns that off.

  A file whose only export is the default was `module.exports = value` before. It is `exports.default` now, as with esbuild, Babel and TypeScript, so `require("./file")` in hand-written CommonJS becomes `require("./file").default`. Bundles still write `module.exports = value`, and `outputExports` (`--output-exports=auto`) works for one file as it does for a bundle. It was ignored before.

- a7e9d92: A class with a `var` in its static block, inside a loop whose variable is used by a function, no longer stops the build for ES5 and React Native. The whole process ended there, a dev server included.
- bbf5b42: Methods of an object that read `super` and stand in front of an `await` or `yield` of the same object work in ES5 output: `{ __proto__: base, m() { return super.m(); }, data: await load(), ...rest }`. They threw "Cannot convert undefined or null to object".
- 32132aa: Read `super` in a default value of an object method from the object, also inside of an async method or a static block of a class for ES2015 to ES2021. It read the parent of the class.
- cec98fc: `super` in methods of objects that are made in a loop with `await` or `yield` in the object reads the prototype of its own object in ES2015 to ES2018 output. All of them read the prototype of the last one: `for (const v of [0, 1]) list.push({ ...(await load()), __proto__: { v }, get g() { return super.v; } })` gave 1, 1.
- f009ac3: Let a function in a `case` use a `let`, `const` or class of the same `switch` in CommonJS, IIFE and UMD output of a module. It failed with "ReferenceError: x is not defined".
- 48a00c5: Accept template strings that stand behind a tagged one with an escape that has no meaning, such as `String.raw` with `\1` or `\u`. Every later template of the file was refused with "Invalid escape sequence in template literal".
- b01fbff: Leave `this` undefined in an async method that is called without its object, in output for targets without async functions. It was the global object when the file is not strict code, such as a CommonJS file with a class: `const { load } = new Store(); load()`.
- ac1c4ff: `unsupported` feature 비트마스크가 32비트를 넘어설 수 있게 폭을 넓혔습니다 (#4628 · #4629 선행).

  `UnsupportedFeatures` 는 `packed struct(u32)` 에 feature 31개가 들어차 **여유 비트가 1개**뿐이었습니다. `async function*`(#4628)과 public class field(#4629)를 다운레벨하려면 비트가 2개 필요하므로 먼저 폭을 넓힙니다. 기존 feature 의 비트 위치는 그대로라 **계산되는 값은 전부 동일**합니다 (ES 타겟 13종 · RN 0.60~0.90 · 엔진 매트릭스 표본을 main 과 대조해 52/52 바이트 일치 확인).

  사용자에게 보이는 변화는 두 가지입니다.
  - `zntc.config.json` / JS API / WASM 의 `unsupported` 값 상한이 `4294967295` → `9007199254740991`(JS 안전 정수). 예전에는 2³² 이상을 주면 `invalid options JSON` 으로 거부됐습니다.
  - `transpile-options.schema.json` 재생성분에 `externalAlias` 가 포함됩니다 — DTO 에는 이미 있었지만 스키마 재생성이 누락돼 빠져 있었습니다.

- 287badc: Build `catch (e) { var e = 1; }` for ES5 and React Native also inside of a loop whose variables are kept by a function, and give the caught value the new value inside of async functions and generators. The build was refused, or the old value stayed.
- 9c30b3e: Keep reading bundle output and diagnostics after large inputs grow WebAssembly memory past 2 GiB. JavaScript could interpret a valid address as a negative offset and throw a RangeError.

## 0.1.10

## 0.1.9

## 0.1.8

### Patch Changes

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

## 0.1.5

## 0.1.4

## 0.1.3

## 0.1.2
