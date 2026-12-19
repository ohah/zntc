# @zntc/wasm

**[English](./README.md)** · 한국어

> [ZNTC](https://github.com/ohah/zntc) 의 WASM 빌드 — 네이티브 바이너리 없이 브라우저 / Deno / Cloudflare Workers 에서 JavaScript / TypeScript / Flow 를 트랜스파일·번들.

[![npm](https://img.shields.io/npm/v/@zntc/wasm.svg)](https://www.npmjs.com/package/@zntc/wasm)
[![License](https://img.shields.io/badge/license-MIT-blue.svg)](https://github.com/ohah/zntc/blob/main/LICENSE)

`@zntc/wasm` 은 ZNTC 파이프라인을 순수 WebAssembly 로 실행합니다. `@zntc/core` 의 NAPI 모듈을 로드할 수 없는 환경 — 브라우저 in-page transpile, Edge runtime, Cloudflare Workers, Deno — 에서 플랫폼별 `.node` 바이너리 없이 동작합니다.

Node / Bun 의 서버사이드 빌드에는 네이티브 속도의 [`@zntc/core`](https://www.npmjs.com/package/@zntc/core) 를 권장합니다. `@zntc/wasm` 은 환경 제약으로 NAPI 를 쓸 수 없을 때 사용하세요.

## 설치

```bash
bun add -D @zntc/wasm
# 또는
npm i -D @zntc/wasm
```

WASM 바이너리가 패키지와 함께 설치됩니다: `zntc.wasm` (~1.1 MB / gzipped 388 KB, transpile 전용), `zntc-bundler.wasm` (~2.0 MB / gzipped 675 KB, bundler).

## 사용법

### Browser / Edge runtime / Workers

```ts
import { init, transpile } from '@zntc/wasm';
import wasmUrl from '@zntc/wasm/zntc.wasm?url'; // Vite 전용 syntax

await init(wasmUrl);
const result = transpile('const x: number = 1;', { filename: 'input.ts' });
console.log(result.code);
```

> Vite 가 아닌 bundler 는 `fetch(new URL('@zntc/wasm/zntc.wasm', import.meta.url))` 또는 각자의 asset import 패턴으로 WASM URL 을 얻습니다.

### Deno / Node.js / Bun (auto-resolve)

```ts
import { init, transpile } from '@zntc/wasm';

await init(); // 동봉된 zntc.wasm 자동 로드 (fs.readFileSync)
const result = transpile('const x: number = 1;', { filename: 'input.ts' });
```

### Bundler 빌드

```ts
import { build, initBundler, bundlerLastErrorMessage, VirtualFileSystem } from '@zntc/wasm';
import wasmUrl from '@zntc/wasm/zntc-bundler.wasm?url';

// 번들러는 실제 파일 시스템 대신 VFS 를 봅니다. entry 의 import 는 여기 등록된
// 경로에서 재귀적으로 해석됩니다.
const vfs = new VirtualFileSystem();
vfs.set('/src/util.ts', 'export const scale = (n: number) => n * 2;');
vfs.set('/src/main.ts', `import { scale } from './util'; export const x = scale(21);`);

await initBundler(vfs, wasmUrl); // transpile 용 init() 와 별도
const out = build('/src/main.ts', { format: 'esm', target: 'es2020' });
if (out === null) throw new Error(bundlerLastErrorMessage());
```

`initBundler()`는 번들러 ABI 8을 요구합니다. 같은 패키지 버전의 JavaScript 래퍼와 `zntc-bundler.wasm`을 사용하세요. 이전 바이너리는 Worker나 자산을 누락할 수 있습니다.

`build()`는 단일 번들이면 `{ code }`를 반환합니다. Worker, 자산, 소스맵이 있으면 `files`도 반환합니다. 진입 코드는 `bundle.js`로, 부속 파일은 각각의 상대 경로 `path`에 저장하세요. `encoding === 'base64'`일 때만 `code`를 base64로 디코딩하고, 그 외에는 UTF-8로 저장하세요.

`codeSplitting`이나 `preserveModules`를 켜려면 `buildChunks(entryPath, options)`를 사용하세요. 진입 파일을 포함한 모든 파일과 경로를 반환하며 의존 모듈이 먼저 올 수 있습니다. `build()`에서 두 옵션 중 하나를 켜면 `null`을 반환합니다.

두 함수 모두 동기식입니다. 성공해도 `bundlerLastErrorMessage()`로 진단을 확인하세요. 해석할 수 없는 import는 외부 참조로 남고 진단이 기록됩니다. export 누락이나 Worker 빌드 실패처럼 출력을 차단하는 오류가 발생하면 `null`을 반환합니다.

VFS 는 파일만 등록하고 디렉토리는 경로 접두사로 존재합니다. 네트워크·IndexedDB 같은 lazy 백엔드를 쓰려면 `VirtualFileSystem` 을 상속해 `get` / `has` / `paths` (그리고 필요하면 `listDir` / `isDir`) 를 override 하세요.

## `@zntc/core` 와 차이

|               | `@zntc/core` (NAPI) | `@zntc/wasm`                              |
| ------------- | ------------------- | ----------------------------------------- |
| 환경          | Node.js / Bun       | + Browser / Edge / Workers / Deno         |
| 속도          | 네이티브            | ~50–70% (WASM 오버헤드)                   |
| 바이너리 크기 | ~4 MB (`.node`)     | 1.1 MB + 2.0 MB (gzipped 388 KB + 675 KB) |
| 설치          | 플랫폼별 prebuilt   | 단일 universal `.wasm`                    |

## 문서

- 저장소: <https://github.com/ohah/zntc>
- 공식 문서: <https://ohah.github.io/zntc>
- 네이티브 빌드: [`@zntc/core`](https://www.npmjs.com/package/@zntc/core)

## 라이센스

MIT
