/**
 * @zntc/core — Native NAPI bindings for the ZNTC TypeScript transpiler.
 *
 * A NAPI native module that supports Node.js, Bun, and Deno.
 * Returns results directly on the JS heap with no global state.
 *
 * @example
 * ```ts
 * import { transpile } from "@zntc/core";
 * const result = transpile("const x: number = 1;", { filename: "input.ts" });
 * console.log(result.code);
 * ```
 */

import { readEnvironment, type EnvironmentBinding } from './src/load-env.ts';
import { AsyncLocalStorage } from 'node:async_hooks';
import { createRequire } from 'module';
import { copyFileSync, existsSync, mkdirSync, rmSync, writeFileSync } from 'fs';
import { join, dirname, resolve, isAbsolute, relative, sep } from 'path';
import { fileURLToPath } from 'url';
import { PLATFORMS, formatSupportedPlatforms, subPackageName } from './src/platforms.ts';

export type { Target, Platform, TranspileOptions, TranspileResult } from '../shared/index';
import type { TranspileOptions, TranspileResult } from '../shared/index';
import {
  buildOptionsJson,
  ES_TARGET_BITS,
  browserslistToUnsupported,
  isPlainObject,
  validateTsConfigRaw,
} from '../shared/index';
import {
  applyRuntimePolyfillsToNapiOptions,
  isEsTarget,
  type RuntimePolyfillOptions,
  type RuntimePolyfillsOption,
} from './src/runtime-polyfills.ts';

export { isPlainObject, validateTsConfigRaw };
export type { RuntimePolyfillOptions, RuntimePolyfillsOption };

// ─── NAPI Module ───

interface OutputFile {
  path: string;
  /** Raw byte content. Exposed by NAPI via `napi_create_buffer_copy` — avoids
   * the string copy + UTF-8 validation cost (safe for binary asset / CSS bundle
   * / source map alike). Equivalent to esbuild OutputFile.contents. */
  contents: Uint8Array;
  /** Lazy UTF-8 decode of `contents`. Decoded once on first access and cached.
   * Equivalent to esbuild OutputFile.text. */
  readonly text: string;
  /** When code splitting, the absolute paths of the modules in this chunk
   * (compatible with rolldown `chunk.moduleIds`). Empty array for a single
   * bundle / asset output. */
  moduleIds?: string[];
  /** The list of symbol names this chunk exports (for cross-chunk validation). */
  exports?: string[];
  /** The final filenames of the other chunks this chunk imports (compatible
   * with rolldown `chunk.imports`). Paths are resolved down to the
   * content-hash. */
  imports?: string[];
}

/** stateless. `attachTextGetter` 의 cache miss 마다 새 인스턴스를 만들지 않도록 module-level singleton. */
const UTF8_DECODER = new TextDecoder('utf-8');

/** NAPI 가 만든 raw OutputFile (`{path, contents}`) 에 lazy `text` getter 를 부착.
 * `text` 는 첫 access 시 `TextDecoder` 로 디코드한 후 캐시 — 대부분의 binary asset
 * (CSS bundle / worker chunk) 은 `text` 가 호출되지 않아 비용 0. `file.contents` 가
 * 후처리에서 reassign (예: `postProcessCssOutputs` 의 minify) 되면 reference 비교로
 * 자동 invalidate.
 *
 * `enumerable: false` — `for..in` / `Object.keys` / `JSON.stringify` 에서 text 를
 * 빼서 contents (Uint8Array → `{0:..,1:..}` 직렬화) 와의 페이로드 중복을 막는다.
 * (esbuild `OutputFile.text` 도 prototype getter 라 enumerable 아님.) */
function attachTextGetter(file: { path: string; contents: Uint8Array }): OutputFile {
  let cachedContents: Uint8Array | undefined;
  let cachedText: string | undefined;
  Object.defineProperty(file, 'text', {
    get(): string {
      if (cachedContents !== file.contents) {
        cachedContents = file.contents;
        cachedText = UTF8_DECODER.decode(cachedContents);
      }
      return cachedText!;
    },
    enumerable: false,
    configurable: true,
  });
  return file as OutputFile;
}

/** NAPI 가 반환한 raw build 결과의 모든 OutputFile 에 `text` getter 를 부착. build /
 * buildSync / buildAppSync 가 공유하는 단일 진입점 — 새 NAPI 진입점 추가 시 drift 방지. */
function wrapOutputFiles<T extends { outputFiles: Array<{ path: string; contents: Uint8Array }> }>(
  result: T,
): T {
  for (const file of result.outputFiles) attachTextGetter(file);
  return result;
}

interface Diagnostic {
  text: string;
  code?: string;
  location?: {
    file: string;
    /** One-based line, when native source coordinates are available. */
    line?: number;
    /** Zero-based UTF-8 byte column. */
    column?: number;
    /** UTF-8 byte offset and byte length in the diagnostic source. */
    offset?: number;
    length?: number;
  };
}

/**
 * RN AssetRegistry.registerAsset metadata — only exposes the fields actually
 * read by the `rn-asset-copy` release copy path. width/height/hash are passed
 * directly to the RN runtime via the in-bundle `registerAsset({...})` call, so
 * they are not duplicated on this side channel.
 */
export interface RnAssetMetadata {
  httpServerLocation: string;
  fileSystemLocation: string;
  name: string;
  type: string;
  scales: number[];
}

interface NativeBuildResult {
  outputFiles: OutputFile[];
  errors: Diagnostic[];
  warnings: Diagnostic[];
  metafile?: string;
  moduleCodes?: Array<{ id: string; code: string }>;
  modulePaths?: string[];
  /** Styles loaded by the page graph, excluding worker-only styles and missing candidates. */
  cssModules?: string[];
  rnAssetMetadata?: RnAssetMetadata[];
  /**
   * Lazy compilation seeds (only when `lazyCompilation: true`): each unparsed
   * dynamic-import target deferred to on-demand build. `pathHash` is the 8-hex
   * `truncate(u32, Wyhash(path))` matching the entry's
   * `__zntc_load_chunk("<stem>-<pathHash>.js")` reference; `path` is the absolute
   * seed module path. A dev server maps a requested chunk URL's hash → seed path
   * (no need to reimplement Wyhash in JS), then rebuilds with `lazyForceParse: [path]`.
   */
  lazySeeds?: Array<{ pathHash: string; path: string }>;
}

interface NativeWatchHandle {
  stop(): void;
  /**
   * 최신 rebuild 의 번들 전체 sourcemap JSON 을 lazy 생성해 반환 (Issue #1727 Phase B).
   * sourcemap 비활성이거나 초기 빌드 전/stop 이후에는 null.
   * dev server 가 `/bundle.js.map` 요청을 받을 때 호출.
   */
  getBundleSourceMap(): string | null;
  /**
   * 최신 rebuild 의 모듈별 sourcemap JSON 을 lazy 생성해 반환.
   * `moduleId` 가 이번 rebuild 에 포함되지 않았으면 null.
   * dev server 가 `/hmr-map/:moduleId` 요청을 받을 때 호출.
   */
  getHmrSourceMap(moduleId: string): string | null;
  /** #4079 PR-2 — 요청된 lazy seed 를 force-parse 누적 등록 (dev materialize). */
  requestLazySeed(path: string): void;
}

interface NativeTsconfigCacheHandle {
  clear(): void;
  size(): number;
}

export interface TokenizeToken {
  kind: string;
  text: string;
  start: number;
  end: number;
  line: number;
  column: number;
  hasNewlineBefore: boolean;
}

export interface TokenizeOptions {
  filename?: string;
}

interface NativeModule extends EnvironmentBinding {
  validateOutputPaths?(layout: {
    inputs: string[];
    outputs: string[];
    roots: string[];
    allowOverwrite: boolean;
    cleanRoot?: string;
  }): void;
  transpile(
    source: string,
    filename: string,
    optionsJson: string,
    cache?: NativeTsconfigCacheHandle,
    configInputs?: string[],
  ): { code: string; map?: string; errors?: string };
  tokenize(source: string, filename: string): TokenizeToken[];
  configureProfile(
    profile: string[],
    level?: 'summary' | 'detailed' | 'per-module' | 'per-pass',
  ): void;
  profileReport(format?: 'table' | 'tree' | 'json' | 'csv'): string;
  /** The format of a build with these options. The rules for a missing one are in Zig. */
  outputFormat(options: BuildOptions): NonNullable<BuildOptions['format']>;
  createTsconfigCache(): NativeTsconfigCacheHandle;
  /**
   * target 문자열(`'es2020'` 또는 `'chrome80,safari14'`) → `unsupported` 비트마스크.
   * 규칙은 네이티브(`transformer/compat.zig`)에 한 벌만 두고 여기서 호출한다 — TS 에 파서를
   * 복제하면 공백 없는 `safari11`·operator·Opera→Chromium 같은 형태에서 바로 갈라진다.
   * 해석 불가면 throw.
   */
  targetToUnsupported(spec: string): number;
  buildSync(options: Record<string, unknown>): NativeBuildResult;
  buildAppSync(options: Record<string, unknown>): NativeBuildResult & { outputCount?: number };
  prepareAppDevSync(options: Record<string, unknown>): {
    entryPath: string;
    entryPaths: string[];
    outputCount?: number;
  };
  build(options: Record<string, unknown>): Promise<NativeBuildResult>;
  watch(options: Record<string, unknown>): NativeWatchHandle;
  benchmark(options: Record<string, unknown>): {
    phases: Record<
      string,
      {
        samples: number;
        mean_ms: number;
        median_ms: number;
        p95_ms: number;
        p99_ms: number;
        min_ms: number;
        max_ms: number;
        stddev_ms: number;
      }
    >;
  };
  /**
   * TLS sanity check — BoringSSL static link 의 runtime 동작 검증.
   * cert/key 한 번 로드 후 즉시 해제. 성공 → undefined, 실패 → throw.
   * 후속 HTTPS dev server NAPI entry 의 토대 + 사용자 cert/key 유효성 빠른 확인.
   */
  tlsSelfCheck(options: { certPath: string; keyPath: string }): void;
  /**
   * In-process dev server (HTTP 또는 HTTPS) 를 native thread 에서 시작.
   * `certPath` + `keyPath` 양쪽 주면 HTTPS, 둘 다 없으면 HTTP. 한쪽만 주면 throw.
   * 반환값은 opaque handle — `stopDevServer(handle)` 으로 graceful shutdown 가능.
   * JS GC 가 handle 수거 시 자동 cleanup (safety net) 이지만 명시 stop 이 정석.
   */
  startDevServer(options: {
    rootDir: string;
    port?: number;
    host?: string;
    entry?: string;
    open?: boolean;
    certPath?: string;
    keyPath?: string;
    quiet?: boolean;
    lazyCompilation?: boolean;
  }): unknown;
  /** startDevServer 가 반환한 handle 로 graceful shutdown. idempotent. */
  stopDevServer(handle: unknown): void;
  /**
   * startDevServer 반환 handle 의 실제 listen port. port=0 (OS-assigned) 으로 시작
   * 했을 때 유용 — 실제 bound port 반환. handle 이 이미 stop 됐으면 throw.
   * 호출은 server.listen() 완료까지 blocking (최대 1s polling).
   */
  getDevServerPort(handle: unknown): number;
}

let native: NativeModule | null = null;

// ─── .node 경로 탐색 ───

// npm 의 `os`/`cpu`/`libc` 매칭으로 platform sub-package 가 자동 install 됨
// (메인 `@zntc/core` 의 optionalDependencies). 사용자 환경에 맞는 1개만 설치.
// PLATFORMS 는 ./src/platforms.ts 의 단일 source — bun build 가 inline.
//
// libc 검출: linux 에서 musl(Alpine) vs glibc(Debian/Ubuntu) 분기 — node 표준
// `process.report.getReport().header.glibcVersionRuntime` 사용 (napi-rs/esbuild
// 동일 패턴, dependency 불필요). glibc 마커가 없으면 musl 로 분류 — Alpine 의도
// 이며, Termux(bionic) 등 다른 비-glibc linux 도 musl 패키지로 떨어짐 (best-effort).
function detectLinuxLibc(): 'glibc' | 'musl' | undefined {
  if (process.platform !== 'linux') return undefined;
  try {
    // @types/node 의 `getReport(): object` 가 너무 좁아 header 접근 불가 →
    // 명시 narrow. 실제 shape 는 Node docs 의 ProcessReport 참고.
    const report = process.report?.getReport() as
      | { header?: { glibcVersionRuntime?: string } }
      | undefined;
    if (report?.header?.glibcVersionRuntime) return 'glibc';
  } catch {
    // process.report 미지원 런타임 → musl fallback
  }
  return 'musl';
}

function getPlatformPackage(): string | null {
  const { platform, arch } = process;
  const libc = detectLinuxLibc();
  const match = PLATFORMS.find(
    (p) => p.npmOs === platform && p.npmCpu === arch && p.npmLibc === libc,
  );
  return match ? subPackageName(match) : null;
}

function findAddon(): string {
  const __dirname = dirname(fileURLToPath(import.meta.url));
  const platformPkg = getPlatformPackage();

  // 1. zig-out 빌드 산출물 우선 (monorepo dev — 항상 최신 바이너리)
  const zigOut = join(__dirname, '../../zig-out/lib/zntc.node');
  if (existsSync(zigOut)) return zigOut;
  const zigOut2 = join(__dirname, '../../../zig-out/lib/zntc.node');
  if (existsSync(zigOut2)) return zigOut2;

  // 2. platform sub-package (npm install — production)
  if (platformPkg) {
    try {
      // CJS 빌드에서 ZNTC 가 import.meta.url → `require("url").pathToFileURL(__filename).href`
      // 로 inline 치환하므로, 같은 const 안에서 `require` 식별자 shadowing → TDZ
      // 회피용 rename. 동작은 동일.
      const nodeRequire = createRequire(import.meta.url);
      return nodeRequire.resolve(platformPkg);
    } catch {
      /* fall through */
    }
  }

  // 3. legacy fallback — 같은/한 단계 위 디렉토리 (구버전 단일 패키지 install 호환)
  const local = join(__dirname, 'zntc.node');
  if (existsSync(local)) return local;
  const parent = join(__dirname, '../zntc.node');
  if (existsSync(parent)) return parent;

  const expected = platformPkg ? ` (expected sub-package: ${platformPkg})` : '';
  throw new Error(
    `@zntc/core: native binary not found for ${process.platform}-${process.arch}${expected}. ` +
      `Supported: ${formatSupportedPlatforms()}. ` +
      'For development run `zig build napi`. ' +
      'If your platform should be supported, please open an issue.',
  );
}

// ─── Public API ───

/**
 * `zntc.config.{ts,js}` 의 타입 체크 / 자동완성을 위한 identity helper.
 *
 * 객체 config 와 함수형 config 를 모두 지원한다.
 *
 * @example
 * ```ts
 * import { defineConfig } from "@zntc/core";
 *
 * export default defineConfig({
 *   entryPoints: ["src/index.ts"],
 *   format: "esm",
 *   sourcemap: true,
 * });
 * ```
 *
 * @example
 * ```ts
 * import { defineConfig } from "@zntc/core";
 *
 * export default defineConfig(({ command, mode, env }) => {
 *   const production = command === "bundle" && mode === "production";
 *
 *   return {
 *     entryPoints: ["src/index.ts"],
 *     minify: production,
 *     define: {
 *       __APP_ENV__: JSON.stringify(env.ZNTC_APP_ENV ?? mode),
 *     },
 *   };
 * });
 * ```
 */
export function defineConfig<T extends UserConfigInput>(config: T): T {
  return config;
}

export {
  defaultConfigEnv,
  findConfigPath,
  findModeConfigPath,
  importAndResolveDefault,
  loadConfig,
  loadModuleDefault,
  mergeUserConfigs,
  moduleInputs,
} from './src/config-loader.ts';
export type {
  ConfigEnv,
  ModuleKind,
  UserConfig,
  UserConfigFn,
  UserConfigInput,
} from './src/config-loader.ts';

/** Read .env files without consulting the shell. Defaults to VITE_ and ZNTC_. */
export function loadEnv(
  mode: string,
  envDir: string,
  prefixes?: string | string[],
  onInput?: (path: string) => void,
): Record<string, string> {
  return readEnvironment(ensureNative(), mode, envDir, prefixes, onInput);
}

/** @internal The CLI lets the shell override keys declared in a file. */
export function loadEnvForCli(
  mode: string,
  envDir: string,
  prefixes?: string | string[],
  onInput?: (path: string) => void,
  html?: Record<string, string>,
): Record<string, string> {
  return readEnvironment(ensureNative(), mode, envDir, prefixes, onInput, process.env, html);
}

/** @internal Resolve a raw app base for the web controller and CLI. */
export function normalizeAppBase(raw: string): string {
  return ensureNative().normalizeAppBase(raw);
}

/** Produce the full import.meta.env object and individual compile-time defines. */
export function envToDefine(
  env: Record<string, string>,
  mode: string,
  baseUrl = '/',
): Record<string, string> {
  return ensureNative().envToDefine(mode, baseUrl, Object.entries(env));
}

export { describeError, eventErrors, formatError, formatErrors } from './src/build-errors.ts';
export type { BuildErrorLike, BuildOutcomeLike, ErrorPlace } from './src/build-errors.ts';
export { isPrivatePath } from './src/private-path.ts';
export { KNOWN_CONFIG_KEYS, suggestKey, warnUnknownKeys } from './src/typo-suggest.ts';
export {
  defineWorkspace,
  filterWorkspaces,
  findWorkspacePath,
  identifyWorkspaceEntries,
  loadIdentifiedConfig,
  loadWorkspace,
  WORKSPACE_EXT_PRIORITY,
} from './src/workspace.ts';
export type {
  IdentifiedWorkspace,
  Workspace,
  WorkspaceEntry,
  WorkspaceEntryInline,
  WorkspaceEntryPath,
  WorkspaceFn,
  WorkspaceInput,
} from './src/workspace.ts';

import type { UserConfigInput } from './src/config-loader.ts';

/**
 * Loads the NAPI addon — called automatically on the first invocation of a
 * native API such as `transpile()`/`build()`/`watch()`, so calling it
 * explicitly is optional. Call it directly only when you need an addon path
 * override (e.g. a custom prebuild). No-op if already loaded.
 */
export function init(addonPath?: string): void {
  if (native) return;
  const path = addonPath ?? findAddon();
  // require shadowing 회피 — findAddon() 참고.
  const nodeRequire = createRequire(import.meta.url);
  native = nodeRequire(path) as NativeModule;
}

/**
 * native handle 을 반환. lazy auto-init 의 단일 진입점.
 * TS 가 module-level mutable `let native` 를 `asserts` 시그니처로도 narrowing 못 해
 * helper 한 곳에 `!` 를 격리. caller 들은 좁혀진 `NativeModule` 을 그대로 사용.
 */
function ensureNative(): NativeModule {
  init();
  return native!;
}

/**
 * Transpiles TypeScript/JSX source code.
 */
/**
 * browserslist 모듈 lazy-load 캐시.
 *
 * Bun/esbuild 같은 번들러는 `require("browserslist")`를 **정적 분석**해서
 * 의존성을 강제 해결하려 한다. browserslist는 optional이므로 (missing 시
 * target으로 graceful fallback) Function 생성자로 require를 감싸 정적
 * resolve를 회피한다. 사용자가 `browserslist` 옵션을 전달했지만 패키지가
 * 설치되어 있지 않으면 친절한 에러 throw.
 */
let _browserslist: ((q: string | string[]) => string[]) | null = null;
let _browserslistResolved = false;

function loadBrowserslist(): ((q: string | string[]) => string[]) | null {
  if (_browserslistResolved) return _browserslist;
  _browserslistResolved = true;
  try {
    // ESM 환경이라 Node/Bun의 createRequire로 런타임 require를 얻는다.
    // 동적 문자열 key를 넘겨 Bun 번들러의 정적 분석을 회피 → browserslist
    // 미설치여도 zntc 자체는 로드 가능 (optional dep).
    const req = createRequire(import.meta.url);
    const name = 'browserslist';
    _browserslist = req(name) as (q: string | string[]) => string[];
  } catch {
    _browserslist = null;
  }
  return _browserslist;
}

/**
 * target | browserslist → UnsupportedFeatures bitmask.
 * browserslist가 지정되면 우선. 둘 다 없으면 0 (esnext).
 */
function resolveUnsupported(options: TranspileOptions): number {
  if (options.browserslist) {
    const bl = loadBrowserslist();
    if (!bl) {
      throw new Error(
        "@zntc/core: 'browserslist' option requires the 'browserslist' package. Install it: bun add browserslist",
      );
    }
    return browserslistToUnsupported(bl(options.browserslist));
  }
  if (!options.target) return 0;
  const esBits = ES_TARGET_BITS[options.target];
  if (esBits !== undefined) return esBits;
  // 엔진 이름 타겟(`safari11`, `chrome60,node16`) — CLI 와 동일하게 네이티브 파서에 위임한다.
  // 예전엔 `?? 0` 으로 떨어져 **다운레벨이 아예 일어나지 않았다**(#4602): `?? 0` 은 esnext 와
  // 같은 값이라 "미지원 타겟" 과 "최신 타겟" 이 구분되지 않았다.
  return ensureNative().targetToUnsupported(options.target);
}

/**
 * Cache of tsconfig autodiscovery walk results (#2367). A NAPI consumer that
 * repeatedly transpiles many files in-process (Vite/Rollup plugin, etc.)
 * creates one instance and reuses it across transpile calls → saves 5–10 fs
 * syscalls per file.
 *
 * Passed via the `cache` option of `transpile()`. When `tsconfigPath` /
 * `tsconfigRaw` is specified, the cache is bypassed and the explicit value is
 * used. The instance is cleaned up automatically on GC — explicit dispose is
 * not required.
 *
 * Aligned with rolldown `TsconfigCache` (the design is an N-slot HashMap, not
 * a single slot).
 *
 * @example
 *   const cache = new TsconfigCache();
 *   for (const file of files) {
 *     transpile(source, { filename: file, cache });
 *   }
 */
export class TsconfigCache {
  /** @internal native handle — unwrapped and used by `transpile()`. Do not use externally. */
  private readonly _handle: NativeTsconfigCacheHandle;

  constructor() {
    this._handle = ensureNative().createTsconfigCache();
  }

  /** Reclaims all cache entries and internal string memory. The instance can be reused. */
  clear(): void {
    this._handle.clear();
  }

  /** Current number of cached entries (testing / debugging). */
  get size(): number {
    return this._handle.size();
  }

  /**
   * Explicit Resource Management (TC39 Stage 4) — `using cache = new TsconfigCache();`
   * automatically calls `clear()` on scope exit. The memory itself is reclaimed
   * by the GC finalizer, so this method only "empties the cache" (the instance
   * can be reused).
   */
  [Symbol.dispose](): void {
    this._handle.clear();
  }

  /** Used by transpile() to extract the native handle — do not use externally (private escape hatch). */
  /** @internal */
  static _unwrap(c: TsconfigCache): NativeTsconfigCacheHandle {
    return c._handle;
  }
}

export function transpile(
  source: string,
  options: TranspileOptions & { cache?: TsconfigCache } = {},
): TranspileResult {
  // 빈 문자열('')은 유효한 입력(빈 출력) — null/undefined/비-string 만 거부.
  if (typeof source !== 'string') throw new Error('@zntc/core: source must be a string');
  validateTsConfigRaw(options.tsconfigRaw);

  const optionsJson = buildOptionsJson(options, resolveUnsupported(options));
  return ensureNative().transpile(
    source,
    options.filename ?? 'input.js',
    optionsJson,
    options.cache ? TsconfigCache._unwrap(options.cache) : undefined,
    (options as { _configInputs?: string[] })._configInputs,
  );
}

export function tokenize(source: string, options: TokenizeOptions = {}): TokenizeToken[] {
  // 빈 문자열('')은 유효한 입력(토큰 0개) — null/undefined/비-string 만 거부.
  if (typeof source !== 'string') throw new Error('@zntc/core: source must be a string');
  return ensureNative().tokenize(source, options.filename ?? 'input.js');
}

export function configureProfile(
  profile: string[],
  level?: 'summary' | 'detailed' | 'per-module' | 'per-pass',
): void {
  ensureNative().configureProfile(profile, level);
}

export function profileReport(format: 'table' | 'tree' | 'json' | 'csv' = 'table'): string {
  return ensureNative().profileReport(format);
}

/** @see {@link NativeModule.tlsSelfCheck} */
export interface TlsSelfCheckOptions {
  certPath: string;
  keyPath: string;
}

/**
 * TLS context init/deinit 만 호출하는 BoringSSL sanity 진입점.
 *
 * cert/key 파일을 한 번 로드해 BoringSSL 의 SSL_CTX 가 정상 생성되는지 검증.
 * Throw 시 message 에 Zig error name 이 포함되어 caller 가 분류 가능
 * (CertLoadFailed / KeyLoadFailed / KeyMismatch 등).
 *
 * NAPI binary 에 BoringSSL 이 static link 되어 있는지 + dlopen 후 symbol resolve
 * 가 동작하는지 빠르게 확인하는 용도. 향후 본격 HTTPS dev server NAPI entry 가
 * 추가되면 그 entry 가 같은 path 사용.
 */
export function tlsSelfCheck(options: TlsSelfCheckOptions): void {
  ensureNative().tlsSelfCheck(options);
}

/** @see {@link NativeModule.startDevServer} */
export interface StartDevServerOptions {
  rootDir: string;
  /**
   * TCP port (0-65535). Default 12300. 0 은 OS-assigned ephemeral port —
   * `getDevServerPort(handle)` 로 실제 값 조회.
   */
  port?: number;
  /** Bind host. "localhost"/"127.0.0.1" (default) 또는 "0.0.0.0". */
  host?: string;
  /** See {@link DevServerOptions.allowedHosts}. */
  allowedHosts?: string[];
  /** `--bundle` entry. 지정 시 dev server 가 bundle 결과 서빙. */
  entry?: string;
  /** Open default browser at server URL. Default false. */
  open?: boolean;
  /** HTTPS cert (PEM). keyPath 와 함께 줘야. */
  certPath?: string;
  /** HTTPS key (PEM). certPath 와 함께 줘야. */
  keyPath?: string;
  /**
   * stderr 의 banner + 모든 routine log silence. NAPI embed default true
   * (자체 logger 가정). false 로 명시하면 stderr 출력. quiet 가드되는 카테고리
   * 전체 리스트는 `src/server/dev_server.zig` 의 `DevServer.routineLog` doc
   * (CANONICAL SCOPE LIST) 참조 — 단일 진실 소스.
   *
   * **critical 진단은 quiet 와 무관 항상 stderr** — init failure (cert 로드 /
   * 디렉토리 못 찾음 / overlay sentinel), start fatal (host parse / listen 실패
   * / watch thread spawn), deinit UAF 경고. 사용자가 throw 메시지 너머의 root
   * cause 를 추적할 수 있도록 보장.
   */
  quiet?: boolean;
  /**
   * Lazy on-demand compilation. Default false. When true, the dev server builds
   * with code-splitting + lazy mode (IIFE registry): only the entry chunk is
   * served at `/bundle.js`, and each dynamic `import()` target is compiled on
   * demand when the browser requests its chunk URL. Reduces cold-start time for
   * large apps (parse work is deferred to first use).
   *
   * **Note**: this is honored by the native (`startDevServer`) dev server only.
   * The `zntc dev` web CLI runs a separate JS dev server that does not yet
   * support lazy compilation — tracked as a backlog item.
   */
  lazyCompilation?: boolean;
}

/** Opaque handle from {@link startDevServer}. */
export type DevServerHandle = object;

/**
 * In-process dev server (HTTP / HTTPS) 를 native thread 에서 시작.
 *
 * 일반 `zntc --serve` 와 동일한 listener / routing / HMR / SSE 동작. NAPI 임베드라
 * Node event loop 는 자유 (별도 thread 에서 listen).
 *
 * 반환된 handle 은 opaque. `stopDevServer(handle)` 로 graceful shutdown. JS GC
 * 가 handle 수거 시 finalizer 가 자동 stop (safety net) — 명시 stop 권장.
 *
 * @example
 * const handle = startDevServer({ rootDir: './public', port: 5173 });
 * try {
 *   await new Promise(r => setTimeout(r, 60_000));
 * } finally {
 *   stopDevServer(handle);
 * }
 */
export function startDevServer(options: StartDevServerOptions): DevServerHandle {
  return ensureNative().startDevServer(options) as DevServerHandle;
}

/** Graceful shutdown — idempotent. */
export function stopDevServer(handle: DevServerHandle): void {
  ensureNative().stopDevServer(handle);
}

/**
 * startDevServer handle 의 실제 listen port.
 *
 * port=0 (OS-assigned ephemeral) 로 시작했을 때 실 bound port 조회. 일반적인
 * test fixture / dynamic 환경에서 free port 자동 할당받고 그 값을 즉시 사용.
 *
 * @example
 * const handle = startDevServer({ rootDir: './public', port: 0 });
 * const port = getDevServerPort(handle);
 * const res = await fetch(`http://127.0.0.1:${port}/`);
 */
export function getDevServerPort(handle: DevServerHandle): number {
  return ensureNative().getDevServerPort(handle);
}

// ─── Build API ───

export type { OutputFile, Diagnostic };

/** Return value of `meta.getModuleInfo(id)` in Rollup `manualChunks(id, meta)`. */
export interface ManualChunksModuleInfo {
  id: string;
  isEntry: boolean;
  /** A module not included in the bundle because it matched an `external`
   * pattern. No AST/source — exposed only as a first-class graph traversal
   * node. */
  isExternal: boolean;
  /** Whether the module may have side effects (compatible with Rollup
   * `hasModuleSideEffects`). Determined by the `package.json` `sideEffects`
   * field or the `treeShaking.moduleSideEffects` option. When `false`, the
   * tree-shaker may remove it if unused. */
  hasModuleSideEffects: boolean;
  /** Module source code (compatible with Rollup `code`).
   * null for external / asset / unparsed modules. Also null if UTF-8 decoding
   * fails. */
  code: string | null;
  /** Whether the module is included in the bundle after tree-shaking
   * (compatible with Rollup `isIncluded`). When `treeShaking: false`, all
   * modules may appear false — it is a mirror flag on Module, so it stays at
   * its default if the tree-shaker does not run. */
  isIncluded: boolean;
  /** The list of names this module exports (compatible with Rollup `exports`).
   * Includes both default and re-export stars. Empty array for external (the
   * graph has no export info). */
  exports: string[];
  /** Synthetic named exports defined by a plugin (compatible with Rollup
   * `syntheticNamedExports`). Always false until the ZNTC plugin context API
   * extension (#1880). */
  syntheticNamedExports: boolean;
  /** Result of the `implicitlyLoadedAfterOneOf` option of `this.emitFile`
   * (Rollup-compatible). Always an empty array until the ZNTC plugin context
   * API (#1880). */
  implicitlyLoadedAfterOneOf: string[];
  /** The opposite direction — modules that must be loaded after this module is
   * implicitly loaded. */
  implicitlyLoadedBefore: string[];
  /** Modules that statically import this module. External modules are also
   * included in the importer list (when itself is external, an in-graph module
   * is the importer). */
  importers: string[];
  /** Modules that dynamically import (`import()`) this module. */
  dynamicImporters: string[];
  /** Modules that this module statically imports. Includes external modules. */
  importedIds: string[];
  /** Modules that this module dynamically imports (`import()`). Includes
   * external modules. */
  dynamicallyImportedIds: string[];
  /** Plugin이 load hook의 `{ meta }`로 부여한 메타데이터 (Rollup `info.meta` 호환).
   * plugin이 meta를 설정하지 않은 모듈은 빈 객체 `{}` (#1880 PR2). */
  meta: Record<string, unknown>;
}

/** The second argument of the `manualChunks` callback — module graph topology lookup. */
export interface ManualChunksMeta {
  /** Look up module info by `id`. null if not found. */
  /** Available during this assignment callback. Retained lookups return null after it exits. */
  getModuleInfo(id: string): ManualChunksModuleInfo | null;
}

/**
 * The `compiler` namespace — per-library 1st-party transform settings
 * (`@next/swc`-compatible surface).
 *
 * The 1st-party counterpart to `babel-plugin-styled-components` /
 * `@emotion/babel-plugin`. Enabling the option alone, without registering a
 * plugin, produces the same transform result.
 */
export interface CompilerOptions {
  /**
   * styled-components 1st-party transform.
   * Same transform intent as `babel-plugin-styled-components` /
   * `@swc/plugin-styled-components`.
   */
  styledComponents?: boolean | StyledComponentsOptions;
  /**
   * emotion 1st-party transform.
   * Same transform intent as `@emotion/babel-plugin` / `@swc/plugin-emotion`.
   */
  emotion?: boolean | EmotionOptions;
}

/** styled-components transform options (`babel-plugin-styled-components`-compatible). */
export interface StyledComponentsOptions {
  /** Auto-assign a displayName for devtools display (default: NODE_ENV !== "production"). */
  displayName?: boolean;
  /** Deterministic componentId hash for stable SSR hydration (default: true). */
  ssr?: boolean;
  /** Include the file name in componentId (default: true). */
  fileName?: boolean;
  /** Minify CSS whitespace (default: true). */
  minify?: boolean;
  /** Recognize template literals downleveled to modern JS (default: true). */
  transpileTemplateLiterals?: boolean;
  /** Tell the minifier that styled.X is side-effect-free (default: false). */
  pure?: boolean;
  /** Namespace prefix for displayName / componentId — isolates multiple styled instances. */
  namespace?: string;
  /**
   * List that makes the displayName prefix fall back to the parent dir when
   * the basename is meaningless (default: `["index"]`). Equivalent to the
   * option of the same name in babel-plugin-styled-components.
   */
  meaninglessFileNames?: string[];
  /**
   * List of import sources to recognize as vendored forks (e.g. `@my-org/styled`,
   * `@my-org/*`, `@{my-org,co}/*`). picomatch-compatible glob — `*`, `?`,
   * `[abc]`/`[a-z]`/`[!abc]`, `{a,b}` (nesting allowed).
   */
  topLevelImportPaths?: string[];
  /**
   * Extract the `<div css={...}>` JSX prop into a module-level styled component
   * (default: false). Opt-in, unlike babel-plugin-styled-components which
   * defaults to true. Supports intrinsic / custom (including
   * jsx_member_expression) / `css\`\`` template / object form / `${expr}`
   * dynamic prop forwarding. On auto-inject, a `styled` binding collision is
   * automatically mangled to `_styled` / `_styled2`.
   */
  cssProp?: boolean;
  /** Emit the [meta] marker (default: false). */
  meta?: boolean;
}

/** emotion transform options (`@emotion/babel-plugin`-compatible). */
export interface EmotionOptions {
  /** Generate a sourceMap (default: true). */
  sourceMap?: boolean;
  /** Auto-assign the variable name as the CSS class label (default: "dev-only"). `false` disables autoLabel. */
  autoLabel?: 'always' | 'dev-only' | 'never' | boolean;
  /** label format string. tokens: `[local]`, `[filename]`, `[dirname]` (default: "[local]") */
  labelFormat?: string;
  /** Import path alias — for using a fork or vendored emotion. */
  importMap?: Record<string, Record<string, { canonicalImport: [string, string] }>>;
}

/**
 * Vite-style dev server options used by `zntc dev` / `zntc --serve`.
 *
 * Note: `startDevServer()` (native NAPI) accepts extra options such as
 * `lazyCompilation` — see {@link StartDevServerOptions}. The `zntc dev` web CLI
 * runs a separate JS dev server and does not honor those yet (backlog).
 */
export interface DevServerOptions {
  /** Port to listen on. CLI `--port` overrides this value. */
  port?: number;
  /** Host to listen on. `true` means `0.0.0.0`, matching Vite. CLI `--host` overrides this value. */
  host?: string | boolean;
  /**
   * More host names the server answers to, for tunnels and reverse proxies. Their pages
   * may also read from the server, as other pages on this machine can. `localhost`, its
   * subdomains, IP addresses and `host` always work. `.a.example` includes every name
   * below it. CLI `--allowed-hosts` overrides this value.
   */
  allowedHosts?: string[];
  /** Exit if the configured port is already in use instead of trying the next port. */
  strictPort?: boolean;
  /** Open the served URL in the browser after startup. CLI `--open` overrides this value. */
  open?: boolean;
}

type BuildTarget = import('../shared/index').Target | (string & {});

/**
 * Common build options shared by all platforms.
 * The `platform` + `target` combination is constrained as a discriminated
 * union in `BuildOptions`.
 */
/** Module Federation `shared` dependency options (a subset of MF2 `SharedConfig`, #3318). */
export interface MfSharedConfig {
  singleton?: boolean;
  requiredVersion?: string;
  strictVersion?: boolean;
  eager?: boolean;
}

/** Module Federation config block (#3318 P1-0). A record shape isomorphic to
 * the webpack/rspack `ModuleFederationPlugin` — targeting the
 * `@module-federation/runtime` contract. **P1-0 is zntc.config parsing &
 * validation only** (emit not wired up; consumed in P1-1+; build()/NAPI mf
 * extraction is also P1-1+). The `shared` array/boolean shorthand is P1-1+ —
 * P1-0 only supports record-of-object. */
export interface ModuleFederationConfig {
  /** remote identifier. Required when using `exposes`/`remotes`. */
  name?: string;
  /** Exposed modules: `{ "./Widget": "./src/Widget.tsx" }`. */
  exposes?: Record<string, string>;
  /** Consumed remotes: `{ remoteA: "remoteA@https://…/mf-manifest.json" }`. */
  remotes?: Record<string, string>;
  /** Shared dependencies: `{ react: { singleton: true, requiredVersion: "^18" } }`.
   * (P1-0: record-of-object only. boolean/array shorthand is P1-1+.) */
  shared?: Record<string, MfSharedConfig>;
  /** share scope name (default `"default"`). */
  shareScope?: string;
}

interface BuildOptionsCommon {
  entryPoints: string[];
  /**
   * Without a format, the extension of the output file decides (`.mjs` is `esm`, `.cjs` is `cjs`),
   * otherwise it is `esm`. Only a React Native bundle in one file is `iife`.
   */
  format?: 'esm' | 'cjs' | 'iife' | 'umd' | 'amd';
  external?: string[];
  /**
   * React Native version target — e.g. `'0.80'`, `'>=0.74'`, `'<=0.84'`, `'==0.76'`.
   * Implies `platform: 'react-native'` and applies a per-version downlevel matrix
   * derived from the RN javascript-environment docs (syntax the docs list as supported
   * stays native; everything else is downleveled) instead of the blunt Hermes preset.
   * Classes and async functions are also downleveled before 0.84, whose compiler was
   * the first to accept them.
   * `>=`/bare/`==` target that version; `<=`/`<` use the most conservative matrix.
   * Conflicts with `platform: 'node' | 'neutral'`.
   */
  rnVersion?: string;
  /**
   * #4438 Disk cache: persist parse/semantic across builds for faster cold rebuilds.
   * `true` enables it at the default dir `node_modules/.cache/zntc`; pass `cacheDir`
   * for a custom path. Opt-in (off by default). Mirrors CLI `--disk-cache`.
   */
  diskCache?: boolean;
  /** #4438 Disk cache directory (implies `diskCache`). Mirrors CLI `--cache-dir`. */
  cacheDir?: string;
  minify?: boolean;
  minifyWhitespace?: boolean;
  minifyIdentifiers?: boolean;
  minifySyntax?: boolean;
  splitting?: boolean;
  /**
   * Lazy on-demand compilation primitive (dev-only). Requires `splitting: true` +
   * `devMode: true`. When true, dynamic `import()` targets are left as UNPARSED
   * "lazy seeds" (emit-skipped); the entry references them by stable path-hash name
   * (`__zntc_load_chunk("<stem>-<pathHash>.js")`), and the result exposes
   * {@link NativeBuildResult.lazySeeds}. A dev server compiles each seed on demand
   * by rebuilding with `lazyForceParse: [seedPath]`. Low-level primitive — the web
   * CLI dev server orchestrates this; most users use it indirectly.
   */
  lazyCompilation?: boolean;
  /**
   * Force-parse specific lazy seeds even under `lazyCompilation: true` — array of
   * dynamic-import target paths to compile eagerly instead of deferring. A dev
   * server passes the requested seed's path here to materialize exactly that
   * on-demand chunk. No effect without `lazyCompilation: true`.
   *
   * **Contract**: each entry must be the EXACT path from a {@link NativeBuildResult.lazySeeds}
   * entry's `.path` (the bundler-resolved absolute path — e.g. symlink-resolved
   * `/private/tmp/...`, not your own `./x` specifier). A path that doesn't match a
   * seed is **silently ignored** (that seed stays lazy). Source these from a prior
   * `lazySeeds` result, never reconstruct them.
   */
  lazyForceParse?: string[];
  /** Rollup `output.inlineDynamicImports` — absorbs the dynamic import target
   * into the importer's chunk and rewrites the `import("./x")` call into an
   * `__esm` wrapper init/exports call. Combine with `splitting: true`. The
   * resulting bundle is runnable as a single file.
   *
   * Preservation guarantees:
   * - namespace identity: `(await import("./x")) === (await import("./x"))`
   * - top-level side effects run once (cached)
   * - live bindings (if the module mutates an `export let`, the change is
   *   reflected on the caller side too)
   */
  inlineDynamicImports?: boolean;
  /** Like Rollup `output.experimentalMinChunkSize` — automatically merges a
   * small common chunk whose (estimated) total module source is under this
   * many bytes into a chunk whose reachability is a superset (no over-fetch).
   * entry/manual/dynamic chunks are preserved. 0/unspecified = disabled. */
  minChunkSize?: number;
  /** Module Federation config (#3318 P1-0). Parsing & validation only — emit
   * is a follow-up (P1-1+). Being a nested object, it is config/`build()`-only
   * (no CLI flag — the whole ecosystem is config-driven). MF2 contract
   * (`name`/`exposes`/`remotes`/`shared`/`shareScope`). */
  mf?: ModuleFederationConfig;
  sourcemap?: boolean;
  /**
   * Source map output format (only meaningful when `sourcemap: true`).
   * esbuild / rolldown-compatible (#2152).
   *  - `"linked"` (default): emit a `.map` file +
   *    `//# sourceMappingURL=<file>.map` comment.
   *  - `"external"`: emit a `.map` file, no URL comment (Sentry/CI standard —
   *    location not disclosed).
   *  - `"inline"`: no `.map` file, embed the JSON as a base64 data URL in a
   *    comment.
   *
   * In watch / dev server environments, `linked` is forced (guarantees
   * HMR + DevTools integration).
   */
  sourcemapMode?: 'linked' | 'external' | 'inline';
  sourcemapDebugIds?: boolean;
  sourcesContent?: boolean;
  treeShaking?: boolean;
  metafile?: boolean;
  keepNames?: boolean;
  shimMissingExports?: boolean;
  flow?: boolean;
  jsxInJs?: boolean;
  charsetUtf8?: boolean;
  /** Escape every character that is not ASCII. `charsetUtf8` takes precedence. */
  asciiOnly?: boolean;
  /** Quotes of string literals. Default: `double`. */
  quotes?: 'double' | 'single' | 'preserve';
  useDefineForClassFields?: boolean;
  experimentalDecorators?: boolean;
  emitDecoratorMetadata?: boolean;
  /** `import { x } from 'mod'` cherry-pick decomposition mapping. The ZNTC
   * equivalent of babel-plugin-lodash and the like (#2393).
   * key = source module name (exact match), value = template (the `{name}`
   * placeholder is replaced with the specifier name).
   *
   * e.g. with `{ lodash: 'lodash/{name}' }`, `import { map } from 'lodash'`
   *      becomes `import map from 'lodash/map'`.
   *
   * Transform conditions (all must hold): named specifiers only, no alias, not
   * type-only. If not met, the original import is kept — a safety net for when
   * the library does not support path imports.
   */
  moduleSpecifierMap?: Record<string, string>;
  banner?: string;
  footer?: string;
  /** Rollup `output.intro`: text to insert before the code inside the format wrapper. */
  intro?: string;
  /** Rollup `output.outro`: text to insert after the code inside the format wrapper. */
  outro?: string;
  globalName?: string;
  /** Rollup `output.globals`: IIFE/UMD external specifier → global variable mapping */
  globals?: Record<string, string>;
  publicPath?: string;
  entryNames?: string;
  chunkNames?: string;
  assetNames?: string;
  /** 이 byte 수 **이하**의 asset 은 별도 파일로 emit 하지 않고 data URL 로 인라인한다
   * (#4466). Vite 의 `assetsInlineLimit` 상당.
   *
   * - 기본값: `4096` (4KB)
   * - `0`: 인라인 끔 — 크기와 무관하게 항상 파일로 emit
   *
   * 인라인된 asset 은 `assetNames` 패턴을 타지 않고, CSS `url()` / import 값이
   * `data:` URI 로 치환된다. */
  assetInlineLimit?: number;
  /** CSS chunk path pattern. Default: `[dir]/[name]` (PR B-4b sub-2; esbuild parity).
   * Supports `[name]`, `[hash]` (content), and `[dir]` (entry-relative). */
  cssNames?: string;
  /** Metro AssetRegistry module path (React Native-only layer).
   * - `undefined`: determined by the platform preset (with
   *   `platform: "react-native"`, the default path is used automatically)
   * - `string`: wrap with the registerAsset at that path as
   *   `module.exports = require(path).registerAsset({...})`
   * - `false`: disabled (export the same URL string as web)
   * Default path: `"react-native/Libraries/Image/AssetRegistry"` */
  assetRegistry?: string | false;
  /** JSX runtime mode. `'preserve'` emits JSX unchanged — only TS annotations
   * are stripped. Use this to delegate JSX handling to a downstream tool (e.g.
   * `@vitejs/plugin-react` / `@preact/preset-vite` / `vite-plugin-solid`).
   * Equivalent to tsc `"jsx": "preserve"`.
   * Known limitation — TS annotations inside an expression container within JSX
   * (e.g. `<Foo prop={value as Type}>`) are left raw, not stripped. */
  jsx?: 'classic' | 'automatic' | 'automatic-dev' | 'preserve';
  jsxFactory?: string;
  jsxFragment?: string;
  jsxImportSource?: string;
  /** Compile-time constant substitution (esbuild `define`-compatible).
   * Keys are identifiers or member expressions like `obj.prop`; values are JS
   * expression strings.
   * e.g. `{ "__DEV__": "false", "process.env.NODE_ENV": '"production"' }` */
  define?: Record<string, string>;
  /** Dev server defaults for `zntc dev` / `zntc --serve`. CLI flags still take precedence. */
  server?: DevServerOptions;
  /** Import path aliases — two forms supported (esbuild / Vite-compatible):
   *
   * 1. **Object form** (esbuild `alias`): exact + prefix matching. Only the
   *    given specifier is substituted.
   *    e.g. `{ react: "preact/compat" }` — `react` or `react/hooks` →
   *    `preact/compat[/hooks]`
   *
   * 2. **Array form** (Vite `resolve.alias`, #2153): supports `RegExp` find.
   *    The first match in order is applied. When `find` is a string it is
   *    prefix-matched; when a RegExp, the host runtime matches and substitutes
   *    via `replacement`.
   *    e.g. `[{ find: /^@\/(.*)$/, replacement: "./src/$1" }]`
   *
   * Substituted **unconditionally before** normal resolution — even an
   * actually-installed package is ignored. For an optional shim, use
   * `fallback` instead (applied only on failure). The array form is also
   * supported in buildSync(), which uses only sync hooks. */
  alias?: Record<string, string> | Array<{ find: string | RegExp; replacement: string }>;
  /**
   * external 로 남는 지정자를 **다른 이름으로 방출** (rollup `output.paths` /
   * webpack object-form `externals` 대응).
   *
   * `alias` 와 달리 **해석에는 관여하지 않는다** — 이미 external 로 확정된 지정자를
   * 출력에 쓸 때만 이름을 바꾼다. 브라우저용 shim 을 번들하지 않고 이름만 갈아끼울 때 쓴다.
   *
   * @example { crypto: 'crypto-browserify' }  // import ... from "crypto-browserify"
   */
  externalAlias?: Record<string, string>;
  /** alias 의 prefix matching 을 끄는 from 목록 — exact 매칭만 허용.
   *
   * `alias` object form 의 기본 동작은 esbuild 처럼 정확/접두사 둘 다 매칭이라
   * `react: "preact/compat"` 가 `react/hooks → preact/compat/hooks` 로도 동작한다.
   * 그러나 alias 값이 **단일 파일** 인 경우 prefix 매칭이 `from/subpath → file.js/subpath`
   * (파일을 디렉토리 취급) 로 깨진다. 이 list 에 from 을 적으면 그 entry 는 exact
   * 매칭만 적용 — subpath import 는 alias 미적용되어 원본 패키지로 resolve.
   *
   * 일반적인 package-to-package alias (`react → preact/compat`) 는 list 에 안 넣음.
   * 주로 wrapper / shim 파일 alias 에서 사용. */
  aliasExact?: string[];
  /** Fallback resolution — applied **only when** normal resolution fails
   * (webpack `resolve.fallback` / Metro `resolver.extraNodeModules`-compatible).
   * If the value is a string, re-resolve to that specifier; if `false`,
   * substitute an empty module.
   * e.g. `{ crypto: "crypto-browserify", fs: false }` */
  fallback?: Record<string, string | false>;
  /** Resolution-blocking patterns (Metro `resolver.blockList` / webpack
   * `IgnorePlugin`-compatible). Absolute paths that match are failed by the
   * resolver and not included in the bundle graph.
   * - `RegExp`: `.source` is extracted and used as the pattern
   * - `string`: used as the regex string as-is
   *
   * Supported syntax: literals, `.*`, `^`, `$`, `\x` escapes. `|`, `[]`, `()`,
   * `+?`, `\w\d` are not supported.
   *
   * With `platform: "react-native"`, Metro's default patterns (`__tests__`,
   * iOS/Android build folders, etc.) are auto-prepended. User patterns are
   * appended after them. */
  blockList?: (RegExp | string)[];
  /**
   * Files that run before everything an entry imports. A name that one of them
   * exports is imported where a module uses it without declaring it. Absolute paths.
   */
  inject?: string[];
  jobs?: number;
  plugins?: ZntcPlugin[];
  /** User-defined chunk splitting — Rollup/rolldown `manualChunks`-compatible
   * (#1027). Receives a module id (absolute path); returning a chunk name
   * groups that module into the chunk of that name. Returning null/undefined
   * uses the existing automatic distribution. Transitive dependencies follow
   * into the same chunk (avoids cross-chunk cycles). Dynamic import targets
   * prefer the manual chunk over an async chunk.
   *
   * The second argument `meta.getModuleInfo(id)` is a graph topology lookup —
   * Rollup-compatible.
   *
   * e.g.:
   * ```ts
   * manualChunks: (id, meta) => {
   *   const info = meta.getModuleInfo(id);
   *   if (info && info.importers.length >= 2) return 'shared';
   *   if (/node_modules\/react/.test(id)) return 'react';
   *   return null;
   * }
   * ```
   */
  manualChunks?: (id: string, meta: ManualChunksMeta) => string | null | undefined;
  /** Per-extension loader override (e.g. { ".png": "file", ".svg": "text" }). */
  loader?: Record<string, string>;
  /** Custom package.json exports conditions. */
  conditions?: string[];
  /** Extension resolution order (e.g. [".ts", ".tsx", ".js"]). */
  resolveExtensions?: string[];
  /** package.json field order (e.g. ["module", "main"]). */
  mainFields?: string[];
  /** Output directory (used when write: true). */
  outdir?: string;
  /** Output file path (for a single entry, used when write: true). */
  outfile?: string;
  /**
   * Multi-format emit (rolldown-style). 배열 길이 >= 2 시 같은 entry 로 각 format 별
   * build() 호출 후 BuildResult.outputsByFormat 에 결과 묶음. 사용자가 한 호출로
   * ESM+CJS 동시 출력. graph 재사용은 현재 미지원 (각 format 마다 graph 재빌드).
   */
  output?: OutputOptions[];
  /** Whether to write to disk (default: false, automatically true when outdir/outfile is set). */
  write?: boolean;
  /** Allow output files to overwrite input files. */
  allowOverwrite?: boolean;
  /** Common base path for entry points (determines the output directory structure). */
  outbase?: string;
  /** Treat all bare imports as external. */
  packagesExternal?: boolean;
  /** Resolve to the link path instead of following symlinks (esbuild/Node-compatible). */
  preserveSymlinks?: boolean;
  /**
   * When normal `node_modules` resolution fails, search once more in the
   * realpath directory of `source_dir`. Used as a fallback when an RN/pnpm
   * peer dependency exists only in a sibling `node_modules` beyond a symlink.
   * Orthogonal to `preserveSymlinks` — they are commonly enabled together.
   */
  resolveSymlinkSiblings?: boolean;
  /**
   * Metro `resolver.disableHierarchicalLookup`-compatible. When true, blocks
   * `node_modules` walk-up resolution outside the entry directory — used in a
   * monorepo to force dependency hoisting or to prevent leakage of modules
   * outside the workspace.
   */
  disableHierarchicalLookup?: boolean;
  /** Ignore @__PURE__ and sideEffects annotations. */
  ignoreAnnotations?: boolean;
  /** Do not tree-shake unused JSX. */
  jsxSideEffects?: boolean;
  /** Bundle analysis output (forces metafile on). */
  analyze?: boolean;
  /** List of label names of labeled statements to remove. */
  dropLabels?: string[];
  /** Remove `console.*` call expression statements in the transformer (#2155). Applied identically for bundle/transpile. */
  dropConsole?: boolean;
  /** Remove `debugger;` statements in the transformer (#2155). Applied identically for bundle/transpile. */
  dropDebugger?: boolean;
  /** List of global function names to mark as pure. */
  pure?: string[];
  /**
   * Diagnostic output level (esbuild-compatible, #2158). NAPI filters the
   * build result's errors/warnings arrays by this level — the items included
   * in `result.errors` / `result.warnings` themselves are reduced.
   *
   *  - `"silent"`: both errors / warnings are empty arrays — even a failure is
   *    observed via the result object (no throw)
   *  - `"error"`: only warnings is an empty array, errors as-is
   *  - `"warning"` (default): both errors + warnings as-is
   *  - `"info"` / `"debug"` / `"verbose"`: same as warning (info-level
   *    diagnostics are not emitted currently)
   */
  logLevel?: 'silent' | 'error' | 'warning' | 'info' | 'debug' | 'verbose';
  /**
   * Diagnostic count limit (esbuild `logLimit`, #2158). 0 means unlimited
   * (default). The same limit applies to each of the errors / warnings arrays
   * — excess items are auto-truncated.
   */
  logLimit?: number;
  /**
   * CJS / UMD entry export format (Rollup `output.exports`-compatible, #2159).
   * Ignored for ESM output.
   *
   *  - `"auto"` (default): default-only → `module.exports = X`. named-only → `exports.X = X`
   *    (no `__esModule` flag). mixed → `exports.X = X` + `__esModule` flag.
   *  - `"named"`: always named (`exports.X = X`). If a default exists, the
   *    `__esModule` flag is added automatically (rolldown `IfDefaultProp`
   *    behavior — no flag when there is no default).
   *  - `"default"`: single `module.exports = X` — only when default-only. If
   *    named is mixed in, warning + empty output.
   *  - `"none"`: no export output.
   */
  outputExports?: 'auto' | 'named' | 'default' | 'none';
  /**
   * Inline tsconfig JSON string (same meaning as esbuild's `tsconfigRaw`).
   * When set, both `tsconfigPath` and autodiscovery are ignored — raw is the
   * single source of truth. compilerOptions such as jsx/target/decorators are
   * applied by the Zig-side `tsconfig_merge`.
   *
   * @example
   *   tsconfigRaw: JSON.stringify({ compilerOptions: { jsx: "react-jsx", jsxImportSource: "preact" } })
   */
  tsconfigRaw?: string;
  /**
   * Path to tsconfig.json (file or directory). When set, compilerOptions are
   * auto-loaded and merged. Fields set explicitly via JS options take
   * precedence — only unspecified fields are filled from the tsconfig values.
   * e.g. "./tsconfig.json" or "./project-dir".
   */
  tsconfigPath?: string;
  /** Additional NODE_PATH resolution paths. */
  nodePaths?: string[];
  /** Line length limit (0=unlimited). */
  lineLimit?: number;
  /** Output file extension override (e.g. ".mjs"). */
  outExtension?: string;
  /** Source map sourceRoot field. */
  sourceRoot?: string;
  /**
   * Where license comments (`/*! *\/`, `//!`, `@license`, `@preserve`) of JS and CSS go.
   * `eof` (default): once each, at the end of the output file. `inline`: where they are.
   * `linked`: into `<file>.LEGAL.txt`, named at the end of the output file.
   * `external`: into that file only.
   */
  legalComments?: 'none' | 'inline' | 'eof' | 'linked' | 'external';
  /** Emit a separate file per module (library build). */
  preserveModules?: boolean;
  /**
   * The folder that the names of preserved files start at, relative to the working directory.
   * Files outside of it, and all files without it, start at the folder that all output files share.
   */
  preserveModulesRoot?: string;
  /**
   * List of profile categories to enable (union with the ZNTC_PROFILE env).
   * e.g. `["all"]`, `["parse", "transform"]`, `["transform.jsx"]`.
   * Specifying a parent auto-enables children too (e.g. "transform" →
   * "transform.jsx"/"transform.ts_strip"/...).
   * Available categories: see docs/design/profile-infrastructure.md.
   */
  profile?: string[];
  /**
   * Profile detail level.
   * - "summary": phase totals only (default)
   * - "detailed": includes sub-phases
   * - "per-module": per-module breakdown
   * - "per-pass": transformer visit level
   */
  profileLevel?: 'summary' | 'detailed' | 'per-module' | 'per-pass';
  /**
   * Profile report output format.
   * - "table": human-readable (default)
   * - "tree": parent/child tree
   * - "json": machine-readable
   * - "csv": spreadsheet
   */
  profileFormat?: 'table' | 'tree' | 'json' | 'csv';
  /** dev mode: wrap modules in a __zntc_register() factory + inject the HMR runtime. */
  devMode?: boolean;
  /** dev mode module ID base path. */
  rootDir?: string;
  /** Enable React Fast Refresh. */
  reactRefresh?: boolean;
  /**
   * Collect dev-mode per-module code. In dev watch mode, opt into delta-only
   * rebuilds when the client can apply HMR without a fresh bundle on disk.
   */
  collectModuleCodes?: boolean;
  /**
   * Skip the initial disk write when the caller already supplied the outputs.
   * Defaults to false. Subsequent rebuilds follow the normal watch policy.
   */
  skipInitialOutput?: boolean;
  /** Add configurable: true to Object.defineProperty (RN/Hermes-compatible). */
  configurableExports?: boolean;
  /** Guarantee ESM execution order — downgrade function declarations to
   * assignments inside the factory to prevent hoisting. Same as Rolldown's
   * strictExecutionOrder. Auto-enabled on the React Native platform. */
  strictExecutionOrder?: boolean;
  /** Wrap entry trigger (`init_X()` / `require_X()`) calls in try/catch +
   * ErrorUtils.reportFatalError. Equivalent mechanism to Metro
   * `guardedLoadModule` (top-level `__r` wrapper) — a module factory throw is
   * shown as fatal in the standard RN LogBox instead of blocking boot. In
   * environments without ErrorUtils (test / browser), the throw is re-thrown
   * as-is. It was discovered when iOS 26.4 Hermes pre-registers spec globals
   * such as `Location` with an immutable descriptor (`configurable: false`)
   * and expo-metro-runtime's unguarded `defineProperty` attempt threw, but the
   * mechanism is OS/engine-agnostic — it covers every module factory throw
   * case. Auto-enabled on the React Native platform; explicit false disables it. */
  entryErrorGuard?: boolean;
  /** Inject a `console.error` setter intercept into the prologue — console.error
   * calls matching any one of the RegExp source string array are silently
   * swallowed. Orthogonal to `entryErrorGuard`. The consumer detects the
   * environment (e.g. expo) and injects the patterns. When empty or
   * unspecified, the wrap itself is not emitted → a vanilla RN CLI build has
   * zero dead code. Not auto-enabled even by the RN preset (the trigger is
   * environment-specific).
   *
   * e.g.: `["^Failed to set polyfill\\.\\s+\\w+\\s+is not configurable\\.?$"]`
   * (the native immutable global collision message of expo `installGlobal.ts`
   * + RN `polyfillObjectProperty`) */
  silentConsoleErrorPatterns?: string[];
  /** Enable scope hoisting (default true). Removes module boundaries within a single chunk and flattens symbols. */
  scopeHoist?: boolean;
  /** Reanimated worklet transform — injects __workletHash/__closure/__initData
   * into functions with the "worklet" directive. Auto-enabled on the React
   * Native platform. */
  workletTransform?: boolean;
  /** The worklet's `__pluginVersion` value (for cross-checking Reanimated dev
   * mode jsVersion). Must be passed the react-native-worklets package version
   * from the user's environment to avoid a runtime error. */
  workletPluginVersion?: string;
  /** RN view config codegen — replaces the `codegenNativeComponent` call in
   * `*NativeComponent.{js,ts}` with an inline view config (#2348). Auto-enabled
   * on the React Native platform. Same as the
   * `GenerateViewConfigJs.generate()` fileTemplate of `@react-native/codegen`.
   * Avoids the Fabric early-register race (`View config not found for
   * component 'X'`). */
  codegenTransform?: boolean;
  /**
   * PR-3: HMR 위상 보존에서 plugin 게이트를 완화하는 **빌드 수준** opt-in 신호(per-plugin 아님).
   * 이 빌드의 모든 plugin 이 결정적·모듈별 순수(ModuleGraph 무접근, 전역 상태/lifecycle 출력 영향
   * 없음)임을 호출자가 보장할 때만 true. RN preset 이 내장 plugin 구성에 대해 자동으로 켠다.
   * 임의 custom plugin 은 비결정 가능하므로 default false. */
  preserveSafePlugins?: boolean;
  /** Global identifiers to reserve during scope hoisting. */
  globalIdentifiers?: string[];
  /** Paths of polyfills to run immediately at bundle start. */
  polyfills?: string[];
  /**
   * Auto-inject core-js-based runtime API polyfills.
   *
   * - `"off"` (default): no automatic runtime polyfills.
   * - `"auto"` / `"usage"`: after resolve/load/transform, detect the APIs
   *   actually used in the bundle graph and inject the modules unsupported by
   *   the target.
   * - `"entry"`: comprehensively inject the core-js ES/Web modules required by
   *   the target into the entry prelude.
   * - Target specification uses a Browserslist query array, like Rspack/SWC
   *   `env.targets`.
   */
  runtimePolyfills?: RuntimePolyfillsOption;
  /** core-js version used for the core-js-compat computation (e.g. `"3.49"`). Same role as `runtimePolyfills.coreJs`. */
  coreJs?: string;
  /** Paths of modules to run immediately before the entry module. */
  runBeforeMain?: string[];
  /** Add directories outside the bundle graph to the watch roots (Metro
   * watchFolders-compatible). Both absolute and relative paths are allowed.
   * The given paths are recursively scanned and included in the watch set. */
  watchFolders?: string[];
  /** File glob whitelist to include when scanning watchFolders (paths relative to the root). */
  watchInclude?: string[];
  /** File globs to exclude when scanning watchFolders (paths relative to the root). */
  watchExclude?: string[];
  /** watch-mode build-complete callback. */
  onReady?: (event: WatchReadyEvent) => void | Promise<void>;
  /** watch-mode rebuild callback. */
  onRebuild?: (event: WatchRebuildEvent) => void | Promise<void>;
  /**
   * watch debounce window in milliseconds — after the first file event, the
   * watcher waits this long for idle before rebuilding, merging rapid saves
   * into one rebuild. Default `16`. Set `0` to rebuild immediately (no debounce;
   * lower latency, but rapid saves may trigger multiple rebuilds). Mirrors the
   * CLI `--watch-delay` flag. Only affects the NAPI `watch()` path.
   */
  watchDelay?: number;
  /**
   * Whether to write the `.map` file to disk (Issue #1727 Phase B).
   *
   * - Default `true` — save `bundle.js.map` to the `output_filename + ".map"`
   *   path.
   * - `false` — skip disk I/O. Recommended when a dev server such as bungae
   *   serves it from a lazy endpoint by calling
   *   {@link WatchHandle.getBundleSourceMap} /
   *   {@link WatchHandle.getHmrSourceMap}.
   */
  emitDiskSourcemap?: boolean;
  /**
   * Per-library 1st-party transform settings (`@next/swc` `compiler`-compatible
   * surface).
   *
   * Currently a type stub — no runtime effect since the Zig transformer does
   * not recognize it yet. Activated in a follow-up epic when the
   * styled-components / emotion 1st-party transforms are introduced.
   *
   * @example
   * ```ts
   * defineConfig({
   *   compiler: {
   *     styledComponents: true,
   *     emotion: { autoLabel: "dev-only" },
   *   },
   * });
   * ```
   */
  compiler?: CompilerOptions;
}

/**
 * BuildOptions: the user-facing public API.
 *
 * When `platform === "react-native"`, the Hermes compatibility matrix is
 * forced, so `target` / `browserslist` cannot be passed (they are ignored at
 * runtime too).
 */
export type BuildOptions =
  | (BuildOptionsCommon & {
      /** React Native (Hermes) preset. target is forced to the Hermes matrix. */
      platform: Extract<import('../shared/index').Platform, 'react-native'>;
      target?: BuildTarget;
      browserslist?: never;
    })
  | (BuildOptionsCommon & {
      platform?: Exclude<import('../shared/index').Platform, 'react-native'>;
      /** ES downlevel target. Rspack-style node/hermes target strings are accepted by the JS wrapper. */
      target?: BuildTarget;
      /** browserslist query (string or string[]). Takes precedence over target when set. */
      browserslist?: string | string[];
    });

export interface WatchErrorEntry {
  /** What kind of error it is, as in a build result. */
  code?: string;
  file: string;
  message: string;
  /** One-based line, when the error has a place in the source. */
  line?: number;
  /** Zero-based UTF-8 byte column. */
  column?: number;
}

export interface WatchReadyEvent {
  /** Compiler diagnostics prevented publication. The watcher remains active. */
  hasBlockingErrors?: boolean;
  /** Initial output could not be written. The watcher remains active. */
  outputError?: string;
  /** Why nothing was published, one error per line. Set with hasBlockingErrors. */
  error?: string;
  /** Compiler diagnostics are independent of disk I/O. */
  errors?: WatchErrorEntry[];
  cssModules?: string[];
  files: number;
  bytes: number;
  /**
   * #3796 — initial 빌드의 output 파일 path 목록. caller (예: `runServe`) 가 outdir scan 없이
   * 정확한 outputFiles 정보를 받아 후속 hook (예: `publishBundleCss`) 호출 가능. contents
   * 는 메모리 비용이 커 path 만 노출 — caller 가 fs read 또는 path 기반 분기.
   */
  outputs?: string[];
  /**
   * D105 PR-B-1 — lazy 빌드(`lazyCompilation: true`)일 때만. 미파싱 lazy seed 들의
   * `{ pathHash, path }` (build 결과 {@link NativeBuildResult.lazySeeds} 와 동일 shape).
   * dev 서버가 watch(lazy)로 HMR 을 유지하며 on-demand lazy 라우팅을 구현하기 위한 **토대 데이터**
   * — 요청 청크 URL `<stem>-<pathHash>.js` 의 해시로 seed 경로를 역참조해 on-demand 컴파일
   * (`build({ lazyForceParse: [path] })`)할 수 있다.
   *
   * **범위**: *initial* 빌드(onReady)에서만 노출. rebuild(HMR)에서 동적 import 추가/삭제로
   * seed 집합이 바뀌는 경우의 갱신 전략(델타 vs full-reload)은 PR-B-2(dev 서버 연동)에서 정한다.
   */
  lazySeeds?: Array<{ pathHash: string; path: string }>;
}

export interface WatchRebuildEvent {
  /** Primary and asset paths on the first full build after publication failed. */
  outputs?: string[];
  /** Failed write. Also reported in error with success=false. */
  outputError?: string;
  /** Asset paths from a successfully published rebuild. */
  assets?: string[];
  cssModules?: string[];
  success: boolean;
  /** Why the rebuild failed, one error per line as `file:line:column: message`. */
  error?: string;
  /**
   * #3799 — Multiple error diagnostics from bundler (success-but-errors path). When the
   * bundler 자체가 throw 하지 않고 success-결과를 반환했지만 diagnostics 에 error severity
   * 가 있는 경우 채워진다. `error` 는 같은 내용을 글로 옮긴 것 — `errors` 가 있으면 우선 사용.
   */
  errors?: WatchErrorEntry[];
  changed?: string[];
  /**
   * Modules were added or dropped, or the app has to start over for another reason. With
   * `updates`, those are enough to catch up. Without them, load the whole output again.
   */
  graphChanged?: boolean;
  updates?: Array<{
    id: string;
    code: string;
    /**
     * Per-module standalone source map (V3 JSON). Populated when the sourcemap
     * option is enabled. When the HMR client attaches it to the eval'd code as
     * a sourceMappingURL data URL, debugger mapping is preserved without
     * regenerating the whole bundle sourcemap (Issue #1248).
     */
    map?: string;
  }>;
  bytes?: number;
  /**
   * Per-phase build time (milliseconds). Exposed only on a successful rebuild.
   *
   * **Base phases** (always measured):
   * - `detect` / `graph` / `link` / `shake` / `emit` / `delta` / `total`
   * Field names exactly match their actual values. The pre-2026-04-22 `parse` /
   * `semantic` were in fact legacy names that held `graph` / `link+shake`
   * respectively and have been removed — they are now exposed only as
   * sub-phases (the real parser / SemanticAnalyzer times).
   *
   * **Sub-phases** (when `ZNTC_PROFILE=<cat>` / `BUNGAE_HMR_PROFILE=1` /
   * `profile: ["<cat>"]` is active):
   * - `scan` / `parse` / `resolve` / `semantic` / `transform` / `codegen` / `metadata`
   * - All 0 when inactive. `parse` is now the real parser time, `semantic` the
   *   real SemanticAnalyzer.
   */
  phaseDurations?: {
    // 기본 phase (항상 측정)

    /** Change detection (mtime scan). */
    detect: number;
    /** Module graph build — resolve + parse + semantic + finalize */
    graph: number;
    /** Scope hoisting + linker */
    link: number;
    /** Tree shaking */
    shake: number;
    /** Code generation (transform + codegen + emit). */
    emit: number;
    /** HMR delta extraction. */
    delta: number;
    /** Total rebuild time (sum of detect → delta). */
    total: number;

    // Sub-phase (profile 활성 시에만)

    /** Scanner tokenization */
    scan: number;
    /** Parser — real parser time only. */
    parse: number;
    /** Dependency resolution */
    resolve: number;
    /** SemanticAnalyzer — real semantic analysis time only. */
    semantic: number;
    /** Transformer total. */
    transform: number;
    /** Codegen total. */
    codegen: number;
    /** Linker metadata build */
    metadata: number;

    // Graph sub-phase (graph 내부 분해)

    /** `graph.build()` / `graph.buildIncremental()` — the module graph construction body. */
    graphBuild: number;
    /** Separate build of the `new Worker(new URL(...))` pattern entry. */
    graphWorker: number;
    /** Phase 1: event queue BFS scan (module discovery + parsing + resolve). */
    graphDiscover: number;
    /** Phase 2-4: DFS exec_index + ExportsKind promotion + TLA propagation. */
    graphFinalize: number;

    // Emit sub-phase (bundler.zig 수준 분해)

    /** Loading `--polyfill` file contents + Flow transpilation. */
    emitPolyfill: number;
    /** Assembling the React Refresh runtime preamble/epilogue (dev + browser). */
    emitRefresh: number;
    /** `emitter.emitWithTreeShaking` / `emitChunks` — the bundle output generation body. */
    emitOutput: number;
    /** `--metafile` / `--analyze` JSON generation. */
    emitMetafile: number;
    /** Per-CSS-entry bundling + lightningcss post-processing. */
    emitCss: number;

    // emit_output 내부 (emitter.emitWithTreeShaking 분해)

    /** Format prologue + polyfill IIFE + runtime helper injection. */
    emitPrelude: number;
    /** Phase 1/1.5/2/2.5 — used_names + cache lookup + emitModule + cache put */
    emitModulePass: number;
    /** Phase 3: module concat + runtime helpers summation + renderChunk + epilogue. */
    emitConcat: number;
    /** Source map V3 JSON generation (VLQ encode + sources content + debugId). */
    emitSourcemapFinalize: number;

    // Link sub-phase (RFC #3940 Sub-PR-L.0e — Lifecycle redesign 의 link 영역 측정).

    /** Link: per-module export map build. */
    linkBuildExportMap: number;
    /** Link: import resolution (binding cross-reference). */
    linkResolveImports: number;
    /**
     * Link: canonical_name 계산. lodash 측정에서 ~50ms — RFC #3940 의 RenameTable
     * 도입 (Phase 2) 후 baseline 으로 활용.
     */
    linkComputeRenames: number;
    /** Link: re-export alias 채우기 (cross-module export name 매핑). */
    linkPopulateReExportAliases: number;
    /** Link: import symbol 채우기. */
    linkPopulateImportSymbols: number;
    /** Link: namespace access 채우기 (namespace import 사용처). */
    linkPopulateNamespaceAccesses: number;
  };
  /** Number of modules reparsed in the incremental graph. Counts cache-missed
   * modules only. Not exposed for full builds. */
  reparsedModules?: number;
  /**
   * D105 PR-C-1: lazy 빌드의 미파싱 seed 목록 `{ pathHash, path }`
   * ({@link WatchReadyEvent.lazySeeds} 와 동일 shape/공식). `lazyCompilation` 이 켜진
   * watch 세션에서 매 rebuild 마다 노출 → dev 서버가 rebuild 중 새로 추가/제거된 동적
   * import seed 집합을 갱신할 수 있다 (onReady 한정이던 PR-B-1 의 rebuild 확장).
   * lazy 빌드가 아니거나 동적 import 가 없으면 생략(`undefined`).
   */
  lazySeeds?: Array<{ pathHash: string; path: string }>;
}

export interface WatchHandle {
  stop(): void;
  /**
   * Lazily generates and returns the full-bundle sourcemap JSON of the latest
   * rebuild (Issue #1727 Phase B).
   *
   * The emit step skips VLQ encoding + sourcesContent attachment, deferring
   * that cost out of HMR latency until request time. Called when the dev
   * server receives a `/bundle.js.map` request.
   *
   * - `null` when sourcemap is disabled / before the initial build / after
   *   `stop()`.
   * - Metro `_processSourceMapRequest` pattern.
   */
  getBundleSourceMap(): string | null;
  /**
   * Lazily generates and returns the per-module sourcemap JSON of the latest
   * rebuild.
   *
   * Called when the dev server receives a `/hmr-map/:moduleId` request.
   * `null` if `moduleId` was not included in this rebuild.
   */
  getHmrSourceMap(moduleId: string): string | null;
  /**
   * #4079 PR-2 — 요청된 lazy seed(동적 import 타겟)를 watch 그래프에서 force-parse 하도록
   * 누적 등록한다. `path` 는 {@link WatchReadyEvent.lazySeeds} / {@link WatchRebuildEvent.lazySeeds}
   * 의 *정확한* 절대경로여야 한다(번들러 해석 경로 — `resolve()` 로 재구성 금지).
   *
   * 호출 즉시 worker 가 다음 rebuild(파일 변경 없이도, ≤200ms 내)에서 그 seed 를 정식 파싱·
   * emit 하고 그 transitive 정적 deps 를 감시 대상에 포함시킨다(dev materialize — `--lazy`
   * 라우트를 방문하면 그 안쪽 파일 편집도 HMR 동작). 중복/`stop()` 후 호출은 no-op.
   *
   * `lazyCompilation`+`splitting` watch 세션에서만 의미 있다.
   */
  requestLazySeed(path: string): void;
}

export interface ZntcPlugin {
  name: string;
  setup(build: PluginBuild): void;
}

/** Plugin hook return value: both sync and async allowed. null/undefined for pass-through. */
type HookResult<T> = T | null | undefined | Promise<T | null | undefined>;
type PluginFailureResult = {
  __zntcPluginFailure: true;
  pluginName: string;
  hookName: string;
  message: string;
  file?: string;
  line?: number;
  column?: number;
};

export interface PluginBuild {
  onResolve(
    /** With `namespace`, only imports written in modules of that namespace. */
    options: { filter: RegExp; namespace?: string },
    callback: (args: {
      path: string;
      importer: string | null;
      /** The namespace of the importer. `file` for files and entry points. */
      namespace: string;
      /** The folder that relative paths and packages are looked up from. */
      resolveDir: string;
    }) => HookResult<{
      path?: string;
      /** The module is not a file but `path` within this namespace, and an `onLoad` has to
       * supply it. The same `path` in another namespace is another module (esbuild-compatible). */
      namespace?: string;
      /** Keep the import statement as-is — resolved at runtime (esbuild-compatible). */
      external?: boolean;
      /** Substitute the module with an empty object (`module.exports = {}`).
       * For mapping when Metro `resolveRequest` returns `{ type: 'empty' }`, or
       * when webpack `resolve.fallback` is `false`. If `path` is omitted, the
       * specifier is used as the identifier. */
      disabled?: boolean;
    }>,
  ): void;
  onLoad(
    /** With `namespace`, only modules of that namespace. `file` stands for files. */
    options: { filter: RegExp; namespace?: string },
    callback: (args: {
      path: string;
      namespace: string;
      /** `{ type }` if an import attribute asks for the file to be read in another way. */
      with: Record<string, string>;
    }) => HookResult<{
      contents: string | Uint8Array;
      /** Defaults to `js` in a namespace. */
      loader?: string;
      /** The folder the imports of this module are looked up from. Defaults to the folder of
       * `path`, or to the working directory if `path` is not absolute. */
      resolveDir?: string;
      map?: unknown;
      /** Rollup `ModuleInfo.meta` 호환 — getModuleInfo(id).meta 로 노출 (#1880 PR2). */
      meta?: Record<string, unknown>;
    }>,
  ): void;
  onTransform(
    options: { filter: RegExp; namespace?: string },
    callback: (args: {
      code: string;
      path: string;
      namespace: string;
    }) => HookResult<{ code: string; map?: unknown }>,
  ): void;
  onRenderChunk(
    options: { filter: RegExp },
    callback: (args: { code: string; chunk: string }) => HookResult<{ code: string }>,
  ): void;
  onGenerateBundle(callback: (outputs: OutputFile[]) => void | Promise<void>): void;
  /**
   * Called once at bundle start. Same as esbuild `onStart`,
   * Rollup/Vite/rolldown `buildStart` (#2156). In watch mode it is called for
   * the initial build and on every rebuild (same as the Rollup 5+ policy).
   *
   * No arguments — same as esbuild `onStart`. `BuildOptions` is already passed
   * during the plugin's own setup.
   */
  onBuildStart(callback: () => void | Promise<void>): void;
  /**
   * Called once at bundle end. Dispatched for both success and failure. On
   * failure, the first fatal diagnostic item is wrapped in an `Error` and
   * passed (#2156). In watch mode it is called for the initial build and on
   * every rebuild.
   *
   * Called before `onCloseBundle`.
   */
  onBuildEnd(callback: (error?: Error) => void | Promise<void>): void;
  /**
   * Called once after output files are written (#2156). Same as Rollup
   * `closeBundle` — used for temp file cleanup, notifying external systems of
   * build completion, etc. In watch mode it is called for the initial build
   * and on every rebuild.
   */
  onCloseBundle(callback: () => void | Promise<void>): void;
  onAstFunction(
    options: { filter: RegExp },
    callback: (info: AstFunctionInfo) => HookResult<AstFunctionResult>,
  ): void;
  /**
   * Fills in the match results of `require.context(dir, recursive, filter,
   * mode)` from the host runtime. (#1579) Since ZNTC has no regex executor of
   * its own (#1771), this is delegated to the host's RegExp — Node V8 / Bun
   * JSC.
   *
   * `options.filter` applies to `dir` (e.g. `/^\.\/app/` to process only a
   * specific directory).
   * Callback return:
   *   - `{ context: string[] }` — array of matched file paths (empty array =
   *     empty context)
   *   - `null`/`undefined` — try the next plugin (if all are null, the graph
   *     emits a require_context_no_handler diagnostic)
   *
   * The callback argument `filter` is the regex body of require.context
   * (without slashes), and `flags` are the regex flags. The host compiles it
   * with `new RegExp(filter, flags)` and then matches.
   */
  onResolveContext(
    options: { filter: RegExp },
    callback: (args: {
      dir: string;
      recursive: boolean;
      filter?: string;
      flags?: string;
      importer: string;
    }) => HookResult<{ context: string[] }>,
  ): void;
}

export interface AstFunctionInfo {
  name: string | null;
  directives: string[];
  closureVars: string[];
  params: string[];
  sourcePath: string;
  bodyText: string;
  flags: { async: boolean; generator: boolean };
}

export interface AstFunctionResult {
  stripDirective?: string;
  trailingCode?: string[];
}

export interface BuildResult {
  /** Build inputs, including worker files, configuration and watched resolution candidates. */
  modulePaths?: string[];
  /** Styles loaded by the page graph, excluding worker-only styles and missing candidates. */
  cssModules?: string[];
  /** Resolver inputs protected from output writes, also included in modulePaths. */
  protectedInputs?: string[];
  /** Dynamic imports deferred by lazy compilation, including their absolute source paths. */
  lazySeeds?: NativeBuildResult['lazySeeds'];
  /** Unfiltered build failure status, including JS lifecycle failures. */
  hasErrors?: boolean;
  /** Unfiltered errors that invalidate output even if imports may stay external. */
  hasBlockingErrors?: boolean;
  outputFiles: OutputFile[];
  errors: Diagnostic[];
  warnings: Diagnostic[];
  metafile?: string;
  outputCount?: number;
  rnAssetMetadata?: RnAssetMetadata[];
  /// Multi-format emit (`BuildOptions.output: OutputOptions[]`) 결과 — format 별로 묶음.
  /// 단일 build/format 모드에서는 undefined.
  outputsByFormat?: Array<{
    format: 'esm' | 'cjs' | 'iife' | 'umd' | 'amd';
    outputFiles: OutputFile[];
  }>;
}

/**
 * Options for building a Vite-style browser application from an HTML entry.
 */
export interface AppBuildOptions {
  /** Permit intentional replacement of input files. */
  allowOverwrite?: boolean;
  /** Remove prior output only after validating every destination. */
  clean?: boolean;
  /** Application root directory used to resolve index.html, public/, and env files. */
  root?: string;
  /** Output directory for the production app build. Defaults to "dist". */
  outdir?: string;
  /** HTML entry file to scan for module scripts, stylesheets, and static assets. */
  entryHtml?: string;
  /** Public assets directory to copy as-is, or false to disable public asset copying. */
  publicDir?: string | false;
  /** Base URL prefix used when rewriting HTML and emitted asset URLs. */
  base?: string;
  /** Environment mode used for .env resolution and import.meta.env defaults. */
  mode?: string;
  /** Directory to load .env files from. Defaults to the application root. */
  envDir?: string;
  /** Environment variable prefixes that are exposed to import.meta.env. */
  envPrefixes?: string[];
  /** @internal Effective root and package values captured by the CLI before config execution. */
  _envValues?: Record<string, string> | undefined;
  /** Additional compile-time defines merged into the underlying bundle build. */
  define?: Record<string, string>;
  /**
   * Import path aliases for the underlying bundle build (`BuildOptions.alias` 와 같은 의미).
   * Object / Array 두 형태 모두 지원한다 (#4649).
   */
  alias?: Record<string, string> | Array<{ find: string | RegExp; replacement: string }>;
  /**
   * @internal Receives the stylesheets from outside the application that nobody has prepared.
   * Nothing is written while there are any.
   */
  _unpreparedStyles?: string[] | undefined;
  /** @internal Whether plain CSS from outside the application has to be prepared as well. */
  _usesPostcss?: boolean | undefined;
  /** Minify emitted JavaScript and CSS when supported by the underlying builder. */
  minify?: boolean;
  /** Emit sourcemaps for bundled application assets. */
  sourcemap?: boolean;
  /** Enable code splitting for the application bundle. */
  splitting?: boolean;
  /** JSX runtime: "automatic" / "automatic-dev" / "classic" / "preserve". */
  jsx?: 'classic' | 'automatic' | 'automatic-dev' | 'preserve';
  /** JSX import source for the automatic runtime (e.g. "react", "@emotion/react"). */
  jsxImportSource?: string;
  /** Classic-runtime JSX factory (e.g. "React.createElement", "h"). */
  jsxFactory?: string;
  /** Classic-runtime JSX fragment (e.g. "React.Fragment"). */
  jsxFragment?: string;
  /** Same meaning as in BuildOptions. An unset field takes its tsconfig value. */
  experimentalDecorators?: boolean;
  emitDecoratorMetadata?: boolean;
  useDefineForClassFields?: boolean;
  verbatimModuleSyntax?: boolean;
  /**
   * tsconfig.json file or the directory holding it. Defaults to the nearest one
   * at or above the entry script, as in `zntc dev`.
   */
  tsconfigPath?: string;
  /** Inline tsconfig JSON string. No tsconfig file is read when it is set. */
  tsconfigRaw?: string;
  /**
   * Per-library 1st-party transform (`@next/swc` `compiler`-compatible
   * surface). Same meaning as in BuildOptions — both bundle / app builds use
   * the same option representation.
   */
  compiler?: CompilerOptions;
  /**
   * Rollup-compatible JS plugins. Same `resolveId`/`load`/`transform` hooks as
   * `BuildOptions.plugins` — app build pipeline 도 같은 dispatcher 를 받는다
   * (#2538 4-4 PR-1).
   */
  plugins?: ZntcPlugin[];
}

/**
 * Options for preparing a Vite-style application for the development server.
 */
export interface AppDevPrepareOptions {
  /** @internal Outputs owned by the native HTML stylesheet writer. */
  _linkedStylesheets?: string[];
  /** @internal Receives the sources of every file published next to the HTML. */
  _pageInputs?: string[];
  /** @internal Receives the names copied from the public directory. */
  _publicFiles?: string[];
  /** @internal Preserve the currently served HTML and refresh its linked CSS. */
  _stylesOnly?: boolean;
  /** @internal False leaves the public files copied by an earlier call in place. */
  _copyPublic?: boolean;
  /** @internal The private copy `root` is, for a host that prepares stylesheets in one. */
  _sourceCopy?: object | undefined;
  /** @internal Source files behind the web adapter's temporary working tree. */
  _configInputs?: readonly string[];
  /** Permit intentional replacement of input files. */
  allowOverwrite?: boolean;
  /** Remove prior output only after validating every destination. */
  clean?: boolean;
  /** Application root directory used to resolve index.html, public/, and env files. */
  root?: string;
  /** Temporary output directory used by the dev server. Defaults to ".zntc-dev". */
  outdir?: string;
  /** HTML entry file to scan for module scripts, stylesheets, and static assets. */
  entryHtml?: string;
  /** Public assets directory to copy as-is, or false to disable public asset copying. */
  publicDir?: string | false;
  /** Base URL prefix used when rewriting dev HTML and asset URLs. */
  base?: string;
  /** Environment mode used for .env resolution. Defaults to "development". */
  mode?: string;
  /** Directory to load .env files from. Defaults to the application root. */
  envDir?: string;
  /** Environment variable prefixes that are exposed to import.meta.env. */
  envPrefixes?: string[];
  /** @internal Effective root and package values captured by the CLI before config execution. */
  _envValues?: Record<string, string> | undefined;
}

/**
 * Result produced after preparing an application entry for dev-server bundling.
 */
export interface AppDevPrepareResult {
  /** Prepared JavaScript entry path that the dev server should bundle and serve. */
  entryPath: string;
  /** Every module script of the page, `entryPath` first. One bundle should run them all. */
  entryPaths: string[];
  /** Number of files emitted while preparing the dev app, when available. */
  outputCount?: number;
}

/**
 * thrown 값을 PluginFailureResult 로 정규화한다. Error / RollupError-like / 문자열 / 기타를
 * 한 가지 모양으로 묶어 NAPI 경계 너머로 전달 가능하게 한다 (#1902).
 */
function normalizePluginFailure(
  pluginName: string,
  hookName: string,
  thrown: unknown,
  fallbackFile?: string | null,
): PluginFailureResult {
  let message = 'Plugin hook failed';
  let file = fallbackFile ?? undefined;
  let line: number | undefined;
  let column: number | undefined;

  if (typeof thrown === 'string') {
    message = thrown;
  } else if (thrown && typeof thrown === 'object') {
    const err = thrown as {
      message?: unknown;
      text?: unknown;
      id?: unknown;
      file?: unknown;
      fileName?: unknown;
      line?: unknown;
      lineNumber?: unknown;
      column?: unknown;
      columnNumber?: unknown;
      loc?: { file?: unknown; line?: unknown; column?: unknown };
    };
    if (typeof err.message === 'string') message = err.message;
    else if (typeof err.text === 'string') message = err.text;
    else message = String(thrown);

    const loc = err.loc;
    const fileCandidate = loc?.file ?? err.id ?? err.file ?? err.fileName;
    if (typeof fileCandidate === 'string' && fileCandidate.length > 0) file = fileCandidate;

    const lineCandidate = loc?.line ?? err.line ?? err.lineNumber;
    const columnCandidate = loc?.column ?? err.column ?? err.columnNumber;
    if (typeof lineCandidate === 'number' && Number.isFinite(lineCandidate)) line = lineCandidate;
    if (typeof columnCandidate === 'number' && Number.isFinite(columnCandidate)) {
      column = columnCandidate;
    }
  } else if (thrown != null) {
    message = String(thrown);
  }

  return {
    __zntcPluginFailure: true,
    pluginName,
    hookName,
    message,
    ...(file ? { file } : {}),
    ...(line !== undefined ? { line } : {}),
    ...(column !== undefined ? { column } : {}),
  };
}

function pluginFailureText(failure: PluginFailureResult): string {
  const location =
    failure.file && failure.line !== undefined
      ? ` (${failure.file}:${failure.line}:${failure.column ?? 0})`
      : failure.file
        ? ` (${failure.file})`
        : '';
  return `Plugin "${failure.pluginName}" failed in ${failure.hookName}: ${failure.message}${location}`;
}

function pluginFailureToDiagnostic(failure: PluginFailureResult): Diagnostic {
  return {
    code: 'plugin_error',
    text: pluginFailureText(failure),
    ...(failure.file
      ? { location: { file: failure.file, line: failure.line, column: failure.column } }
      : {}),
  };
}

function collectPluginDiagnostics(result: BuildResult, dispatcher: PluginDispatcherLifecycle) {
  for (const failure of dispatcher.takeLifecycleFailures()) {
    result.errors.push(pluginFailureToDiagnostic(failure));
    result.hasErrors = true;
    result.hasBlockingErrors = true;
  }
  for (const warning of dispatcher.takePluginWarnings()) result.warnings.push(warning);
}

function serializePluginSourceMap(map: unknown): string | null {
  if (map == null) return null;
  if (typeof map === 'string') {
    try {
      JSON.parse(map);
    } catch (err) {
      throw new Error(`Invalid sourcemap: ${err instanceof Error ? err.message : String(err)}`);
    }
    return map;
  }
  if (typeof map !== 'object') {
    throw new Error(`Invalid sourcemap: expected object, string, null, or undefined`);
  }
  try {
    return JSON.stringify(map);
  } catch (err) {
    throw new Error(`Invalid sourcemap: ${err instanceof Error ? err.message : String(err)}`);
  }
}

function isPromiseLike(value: unknown): value is PromiseLike<unknown> {
  return (
    value != null &&
    (typeof value === 'object' || typeof value === 'function') &&
    typeof (value as { then?: unknown }).then === 'function'
  );
}

function silenceUnsupportedSyncPromise(value: PromiseLike<unknown>): void {
  Promise.resolve(value).catch(() => {});
}

function syncPluginPromiseFailure(
  pluginName: string,
  hookName: string,
  file?: string | null,
): PluginFailureResult {
  return normalizePluginFailure(
    pluginName,
    hookName,
    new Error(
      'buildSync() does not support async plugin hooks. Return a synchronous value or use build() instead.',
    ),
    file,
  );
}

function isPluginFailureResult(value: unknown): value is PluginFailureResult {
  return Boolean(
    value &&
    typeof value === 'object' &&
    (value as { __zntcPluginFailure?: unknown }).__zntcPluginFailure === true,
  );
}

/**
 * plugin meta object 를 deep merge (#1880 #3664 P1). nested object 는 재귀 merge, 그 외(scalar/
 * array/타입불일치)는 `source`(나중 plugin) 우선 — Rollup 의 hook 순서 의미와 일치. Zig 쪽
 * `mergeMetaJson`(graph/plugins.zig)과 동일 규칙(object recurse / later wins / array 덮어쓰기).
 * transform chain 의 여러 plugin meta 를 단일 결과로 합칠 때 사용.
 */
function deepMergeMeta(
  target: Record<string, unknown>,
  source: Record<string, unknown>,
): Record<string, unknown> {
  const out: Record<string, unknown> = { ...target };
  for (const key of Object.keys(source)) {
    const sv = source[key];
    const tv = out[key];
    const merged =
      sv != null &&
      typeof sv === 'object' &&
      !Array.isArray(sv) &&
      tv != null &&
      typeof tv === 'object' &&
      !Array.isArray(tv)
        ? deepMergeMeta(tv as Record<string, unknown>, sv as Record<string, unknown>)
        : sv;
    // `out[key] =` 의 [[Set]] 은 `__proto__`/`constructor` 키에서 setter 를 타 데이터가 손실되고
    // Zig mergeMetaJson(plain string 키 보존)과 발산한다. defineProperty 로 own data 를 할당해
    // setter 를 우회 → JS↔Zig 동일 결과 + prototype 오염 차단 (code-review).
    Object.defineProperty(out, key, {
      value: merged,
      writable: true,
      enumerable: true,
      configurable: true,
    });
  }
  return out;
}

/**
 * `serializePluginSourceMap` 의 throw (invalid map JSON) 를 결과 객체로 wrap.
 * generator 본체는 runner 의 try/catch 밖에서 실행되므로 직접 normalize 가 필요하다.
 */
function safeSerializeSourceMap(
  map: unknown,
): { ok: true; map: string | null } | { ok: false; err: unknown } {
  try {
    return { ok: true, map: serializePluginSourceMap(map) };
  } catch (err) {
    return { ok: false, err };
  }
}

function mapMaybePromise<T, U>(value: T | PromiseLike<T>, mapper: (value: T) => U): U | Promise<U> {
  if (isPromiseLike(value)) return Promise.resolve(value).then(mapper);
  return mapper(value);
}

type HookOptions = { filter: RegExp; namespace?: string };
type HookEntry = {
  pluginName: string;
  filter: RegExp;
  namespace?: string;
  callback: (...args: any[]) => any;
};
/** What a module is called towards plugins, and the plugin that put it into a namespace. */
type ModuleName = {
  path: string;
  namespace: string;
  pluginName?: string;
  /** The import attribute that made it another module than a plain import of the file. */
  with?: { type: string };
};
type PluginDispatcherLifecycle = {
  takeLifecycleFailures(): PluginFailureResult[];
  /** plugin hook 의 `this.warn(...)` 으로 수집된 경고를 꺼내 result.warnings 로 surfacing. */
  takePluginWarnings(): Diagnostic[];
  /** Native graph pre-pass needs to know whether a module may gain AST references. */
  hasAstFunctionHooks: boolean;
};
type PluginDispatcher = ((
  hookName: string,
  arg1: unknown,
  arg2: string | null,
  getModuleInfo?: (id: string) => ManualChunksModuleInfo | null,
  resolve?: NativeResolveFn,
  emitFile?: NativeEmitFileFn,
  getFileName?: NativeGetFileNameFn,
) => Promise<unknown>) &
  PluginDispatcherLifecycle;
type SyncPluginDispatcher = ((
  hookName: string,
  arg1: unknown,
  arg2: string | null,
  getModuleInfo?: (id: string) => ManualChunksModuleInfo | null,
  resolve?: NativeResolveFn,
  emitFile?: NativeEmitFileFn,
  getFileName?: NativeGetFileNameFn,
) => unknown) &
  PluginDispatcherLifecycle;

type PluginRegistry = {
  hooks: Record<string, HookEntry[]>;
  generateBundleCallbacks: Array<{
    pluginName: string;
    callback: (outputs: OutputFile[]) => void | Promise<void>;
  }>;
  buildStartCallbacks: Array<{ pluginName: string; callback: () => void | Promise<void> }>;
  buildEndCallbacks: Array<{
    pluginName: string;
    callback: (error?: Error) => void | Promise<void>;
  }>;
  closeBundleCallbacks: Array<{ pluginName: string; callback: () => void | Promise<void> }>;
  astFunctionHooks: HookEntry[];
  lifecycleFailures: PluginFailureResult[];
  /** plugin 의 `this.warn(...)` 누적 — build/buildSync 가 result.warnings 로 옮긴다. */
  pluginWarnings: Diagnostic[];
  /** plugin 이름별 context(`this` 바인딩) 캐시 — 한 빌드 동안 동일 plugin 은 같은 context 를 본다. */
  contexts: Map<string, RollupPluginContext>;
  /** Modules outside the `file` namespace, by the id the native side knows them by. */
  namespaced: Map<string, ModuleName>;
  /** The `resolveDir` that `onLoad` returned, by module id. */
  resolveDirs: Map<string, string>;
};

function collectPluginRegistry(plugins: ZntcPlugin[]): PluginRegistry {
  const registry: PluginRegistry = {
    hooks: {
      resolveId: [],
      load: [],
      transform: [],
      renderChunk: [],
      resolveContext: [],
    },
    generateBundleCallbacks: [],
    buildStartCallbacks: [],
    buildEndCallbacks: [],
    closeBundleCallbacks: [],
    astFunctionHooks: [],
    lifecycleFailures: [],
    pluginWarnings: [],
    contexts: new Map(),
    namespaced: new Map(),
    resolveDirs: new Map(),
  };

  for (const plugin of plugins) {
    const entry = (opts: HookOptions, callback: HookEntry['callback']): HookEntry => ({
      pluginName: plugin.name,
      filter: stripStatefulFilterFlags(opts.filter),
      namespace: opts.namespace,
      callback,
    });
    const build: PluginBuild = {
      onResolve(opts, cb) {
        registry.hooks.resolveId.push(entry(opts, cb));
      },
      onLoad(opts, cb) {
        registry.hooks.load.push(entry(opts, cb));
      },
      onTransform(opts, cb) {
        registry.hooks.transform.push(entry(opts, cb));
      },
      onRenderChunk(opts, cb) {
        registry.hooks.renderChunk.push({
          pluginName: plugin.name,
          filter: stripStatefulFilterFlags(opts.filter),
          callback: cb,
        });
      },
      onGenerateBundle(cb) {
        registry.generateBundleCallbacks.push({ pluginName: plugin.name, callback: cb });
      },
      onBuildStart(cb) {
        registry.buildStartCallbacks.push({ pluginName: plugin.name, callback: cb });
      },
      onBuildEnd(cb) {
        registry.buildEndCallbacks.push({ pluginName: plugin.name, callback: cb });
      },
      onCloseBundle(cb) {
        registry.closeBundleCallbacks.push({ pluginName: plugin.name, callback: cb });
      },
      onAstFunction(opts, cb) {
        registry.astFunctionHooks.push({
          pluginName: plugin.name,
          filter: stripStatefulFilterFlags(opts.filter),
          callback: cb,
        });
      },
      onResolveContext(opts, cb) {
        registry.hooks.resolveContext.push({
          pluginName: plugin.name,
          filter: stripStatefulFilterFlags(opts.filter),
          callback: cb,
        });
      },
    };
    plugin.setup(build);
  }

  return registry;
}

function moduleName(reg: PluginRegistry, id: string): ModuleName {
  const known = reg.namespaced.get(id);
  if (known) return known;
  const type = /[?&]with=(text|bytes|json|css)$/.exec(id);
  return type
    ? { path: id.slice(0, type.index), namespace: 'file', with: { type: type[1] } }
    : { path: id, namespace: 'file' };
}

function moduleId(name: Pick<ModuleName, 'path' | 'namespace'>): string {
  return name.namespace === 'file' ? name.path : `${name.namespace}:${name.path}`;
}

function moduleResolveDir(reg: PluginRegistry, id: string | null): string {
  if (id === null) return process.cwd();
  const { path } = moduleName(reg, id);
  return reg.resolveDirs.get(id) ?? (isAbsolute(path) ? dirname(path) : process.cwd());
}

function hookMatches(hook: HookEntry, target: string, namespace: string): boolean {
  return (!hook.namespace || hook.namespace === namespace) && hook.filter.test(target);
}

/** What an `onResolve` or `onLoad` callback returned, in the terms of the native side. */
function nativeHookResult(
  reg: PluginRegistry,
  hookName: string,
  pluginName: string,
  id: string,
  result: object,
): object {
  if (hookName === 'resolveId') {
    const { path, namespace } = result as { path?: string; namespace?: string };
    if (!path || !namespace || namespace === 'file') return result;
    const name = { path, namespace, pluginName };
    reg.namespaced.set(moduleId(name), name);
    return { ...result, path: moduleId(name), virtual: true };
  }
  const { resolveDir, loader } = result as { resolveDir?: string; loader?: string };
  if (resolveDir) reg.resolveDirs.set(id, resolve(resolveDir));
  else reg.resolveDirs.delete(id);
  if (!reg.namespaced.has(id)) {
    return resolveDir ? { ...result, resolveDir: moduleResolveDir(reg, id) } : result;
  }
  return { ...result, loader: loader ?? 'js', resolveDir: moduleResolveDir(reg, id) };
}

/**
 * Dispatcher 가 한 번에 실행하고 싶은 plugin hook 호출 단위. generator 가 yield 하면
 * runner (async/sync) 가 callback 을 실제 실행하고 결과 (또는 실패) 를 다시 보낸다.
 */
type HookCall = {
  callback: () => unknown;
  pluginName: string;
  hookName: string;
  fallbackFile?: string | null;
};

/** runner 가 generator 로 돌려보내는 값: 정상 결과 또는 normalize 된 실패. */
type DispatchedHookResult = unknown | PluginFailureResult;

/**
 * lifecycle hook (generateBundle / buildStart / buildEnd / closeBundle) 의 callback 배열,
 * arg, 실패를 lifecycleFailures 로 surfacing 할지 여부를 묶어서 반환. 매칭 안 되면 null.
 */
function lifecycleHookSpec(
  reg: PluginRegistry,
  hookName: string,
  arg1: unknown,
): {
  callbacks: Array<{ pluginName: string; callback: (arg: any) => unknown }>;
  arg: unknown;
  surfaceFailures: boolean;
} | null {
  switch (hookName) {
    case 'generateBundle': {
      // NAPI 는 raw `{path, contents}` 만 노출 — plugin callback 이 `outputs[i].text` 를 쓸 수
      // 있도록 main build entry 와 동일하게 lazy getter 부착.
      const outputs = arg1 as Array<{ path: string; contents: Uint8Array }>;
      for (const file of outputs) attachTextGetter(file);
      return {
        callbacks: reg.generateBundleCallbacks,
        arg: outputs as OutputFile[],
        surfaceFailures: false,
      };
    }
    case 'buildStart':
      return { callbacks: reg.buildStartCallbacks, arg: undefined, surfaceFailures: false };
    case 'buildEnd': {
      const msg = arg1 as string;
      return {
        callbacks: reg.buildEndCallbacks,
        arg: msg && msg.length > 0 ? new Error(msg) : undefined,
        surfaceFailures: true,
      };
    }
    case 'closeBundle':
      return { callbacks: reg.closeBundleCallbacks, arg: undefined, surfaceFailures: true };
    default:
      return null;
  }
}

type NativeResolveFn = (
  source: string,
  importer?: string | null,
  options?: unknown,
) => { id: string; external: boolean } | null;

// #1880 PR5/6: native emitFile 콜백. JS 가 검증한 `{ fileName?, name?, source }` 를 받아 EmitStore
// 에 등록하고 reference id("asset-N") 를 sync 반환한다(실패 시 null). 검증은 JS emitFile 슬롯이 수행.
type NativeEmitFileFn = (file: {
  fileName?: string;
  name?: string;
  source?: string | Uint8Array;
  chunkId?: string;
  chunkName?: string;
  chunkFileName?: string;
  chunkImplicitlyLoadedAfterOneOf?: string[];
}) => string | null;
// #1880 PR6: native getFileName 콜백. reference id → 최종 출력 파일명(미등록이면 null).
type NativeGetFileNameFn = (referenceId: string) => string | null;

type NativeHookPorts = {
  getModuleInfo?: (id: string) => ManualChunksModuleInfo | null;
  resolve?: NativeResolveFn;
  emitFile?: NativeEmitFileFn;
  getFileName?: NativeGetFileNameFn;
};

type HookScope = {
  context?: RollupPluginContext;
  viteContext?: RollupPluginContext;
  ports?: NativeHookPorts;
};

// The JS context is stable across calls. Native handles are borrowed from
// one invocation and must also expire in tasks spawned by that invocation.
const hookScope = new AsyncLocalStorage<HookScope>();

function nativePorts(context: unknown, allowVite = false): NativeHookPorts | undefined {
  const scope = hookScope.getStore();
  if (!scope || !context) return;
  if (scope.context === context || (allowVite && scope.viteContext === context)) return scope.ports;
}

function getPluginContext(reg: PluginRegistry, pluginName: string): RollupPluginContext {
  let ctx = reg.contexts.get(pluginName);
  if (!ctx) {
    ctx = createRollupPluginContext(pluginName, (d) => reg.pluginWarnings.push(d));
    reg.contexts.set(pluginName, ctx);
  }
  const scope = hookScope.getStore();
  if (scope) scope.context = ctx;
  return ctx;
}

/**
 * 플러그인 filter 정규식을 무상태로 정규화. `g`/`y` 플래그 정규식의 `.test()` 는 lastIndex 를
 * 누적(stateful)해, 같은 정규식으로 여러 파일을 검사하면 격번으로 skip 된다(#4291). 등록 시
 * 플래그를 제거해 immutable·무상태 정규식으로 저장한다 — 사용자 RegExp 객체는 변형하지 않는다.
 */
function stripStatefulFilterFlags(re: RegExp): RegExp {
  if (!re.global && !re.sticky) return re;
  return new RegExp(re.source, re.flags.replace(/[gy]/g, ''));
}

/**
 * Dispatcher 본체를 generator 로 작성해서 async/sync runner 가 동일 body 를 driving 한다.
 * 분기별 (astFunction / resolveContext / lifecycle / transform-chain / first-match) 결정은
 * 여기서 한 번만 정의되고 callback 실행 / Promise 처리만 runner 로 위임된다.
 */
function* dispatchHook(
  reg: PluginRegistry,
  hookName: string,
  arg1: unknown,
  arg2: string | null,
): Generator<HookCall, unknown, DispatchedHookResult> {
  // astFunction: arg1 이 JSON 직렬화된 FunctionInfo. 첫 매칭 plugin 의 non-null 반환을 채택.
  if (hookName === 'astFunction') {
    if (reg.astFunctionHooks.length === 0) return null;
    let info: AstFunctionInfo;
    try {
      info = JSON.parse(arg1 as string) as AstFunctionInfo;
    } catch {
      return null;
    }
    for (const h of reg.astFunctionHooks) {
      if (!h.filter.test(info.sourcePath)) continue;
      const result = yield {
        callback: () => h.callback.call(getPluginContext(reg, h.pluginName), info),
        pluginName: h.pluginName,
        hookName: 'astFunction',
        fallbackFile: info.sourcePath,
      };
      if (isPluginFailureResult(result)) return result;
      if (result != null) return result;
    }
    return null;
  }

  // resolveContext: arg1 = JSON({ dir, recursive, filter, flags, importer }), arg2 = null. (#1579 Phase 2.5)
  // 결과 형식: { context: string[] } — 매칭 파일 경로 배열. null/undefined 반환 시 graph 가
  // require_context_no_handler diagnostic emit.
  if (hookName === 'resolveContext') {
    if (reg.hooks.resolveContext.length === 0) return null;
    let args: {
      dir: string;
      recursive: boolean;
      filter?: string;
      flags?: string;
      importer: string;
    };
    try {
      args = JSON.parse(arg1 as string);
    } catch {
      return null;
    }
    for (const h of reg.hooks.resolveContext) {
      if (!h.filter.test(args.dir)) continue;
      const result = yield {
        callback: () => h.callback.call(getPluginContext(reg, h.pluginName), args),
        pluginName: h.pluginName,
        hookName: 'resolveContext',
        fallbackFile: args.importer,
      };
      if (isPluginFailureResult(result)) return result;
      if (result != null) return result;
    }
    return null;
  }

  // generateBundle / buildStart / buildEnd / closeBundle: filter 없이 sequential 실행.
  // 한 plugin 실패가 다른 plugin 차단 안 되도록 첫 실패만 capture 후 나머지 계속 (#1902).
  // buildEnd / closeBundle 실패는 lifecycleFailures 로만 surfacing — return value 는 항상 null
  // (native bundler 가 lifecycle hook 의 PluginFailed 를 swallow 하므로 dual channel 의미 없음).
  {
    const spec = lifecycleHookSpec(reg, hookName, arg1);
    if (spec) {
      let firstFailure: PluginFailureResult | null = null;
      for (const { pluginName, callback } of spec.callbacks) {
        const result = yield {
          callback: () => callback.call(getPluginContext(reg, pluginName), spec.arg),
          pluginName,
          hookName,
        };
        if (isPluginFailureResult(result) && firstFailure == null) firstFailure = result;
      }
      if (spec.surfaceFailures) {
        if (firstFailure) reg.lifecycleFailures.push(firstFailure);
        return null;
      }
      return firstFailure;
    }
  }

  // transform/renderChunk: 체이닝 (이전 결과의 code가 다음 입력). transform 만 source map 누적.
  if (hookName === 'transform' || hookName === 'renderChunk') {
    const hookList = reg.hooks[hookName];
    if (!hookList) return null;
    let currentCode = arg1 as string;
    let changed = false;
    const sourceMaps: string[] = [];
    // #1880 #3664 P1: transform chain 의 여러 plugin meta 를 deep merge(나중 plugin 우선, nested
    // 보존). 단일 결과로 native 에 전달 → Zig 가 load meta 와 다시 deep merge. transform 만 해당.
    let mergedMeta: Record<string, unknown> | undefined;
    const name =
      hookName === 'transform'
        ? moduleName(reg, arg2 ?? '')
        : { path: arg2 ?? '', namespace: 'file' };
    for (const h of hookList) {
      if (!hookMatches(h, name.path, name.namespace)) continue;
      const cbArgs =
        hookName === 'transform'
          ? { code: currentCode, path: name.path, namespace: name.namespace }
          : { code: currentCode, chunk: arg2 };
      const result = yield {
        callback: () => h.callback.call(getPluginContext(reg, h.pluginName), cbArgs),
        pluginName: h.pluginName,
        hookName,
        fallbackFile: arg2,
      };
      if (isPluginFailureResult(result)) return result;
      if (result != null) {
        const obj = result as { code?: unknown; map?: unknown; meta?: unknown };
        const newCode = typeof result === 'string' ? result : obj.code;
        if (typeof newCode === 'string') {
          currentCode = newCode;
          changed = true;
        }
        if (hookName === 'transform' && typeof result === 'object' && 'map' in obj) {
          const r = safeSerializeSourceMap(obj.map);
          if (!r.ok) return normalizePluginFailure(h.pluginName, hookName, r.err, arg2);
          if (r.map != null) sourceMaps.push(r.map);
        }
        if (hookName === 'transform' && typeof result === 'object' && obj.meta != null) {
          if (typeof obj.meta !== 'object') {
            // Rollup 은 object meta 만 — primitive 는 무시(load/resolveId 경로와 동일 정책).
          } else {
            mergedMeta =
              mergedMeta === undefined
                ? { ...(obj.meta as Record<string, unknown>) }
                : deepMergeMeta(mergedMeta, obj.meta as Record<string, unknown>);
          }
        }
      }
    }
    let metaJson: string | undefined;
    if (mergedMeta !== undefined) {
      try {
        metaJson = JSON.stringify(mergedMeta);
      } catch (err) {
        return normalizePluginFailure('transform-chain', hookName, err, arg2);
      }
    }
    // code 변경 없이 meta 만 있어도 native 로 전달해야 한다(meta-only transform).
    return changed || metaJson !== undefined
      ? {
          ...(changed ? { code: currentCode } : {}),
          ...(sourceMaps.length > 0 ? { maps: sourceMaps } : {}),
          ...(metaJson !== undefined ? { meta: metaJson } : {}),
        }
      : null;
  }

  // resolveId/load: 첫 번째 매칭 plugin 의 non-null 반환을 채택.
  if (hookName !== 'resolveId' && hookName !== 'load') return null;
  const isLoad = hookName === 'load';
  const fallbackFile = isLoad ? (arg1 as string) : arg2;
  const subject = moduleName(reg, fallbackFile ?? '');
  const path = isLoad ? subject.path : (arg1 as string);
  const cbArgs = isLoad
    ? { path, namespace: subject.namespace, with: subject.with ?? {} }
    : {
        path,
        importer: arg2 === null ? null : subject.path,
        namespace: subject.namespace,
        resolveDir: moduleResolveDir(reg, arg2),
      };
  for (const h of reg.hooks[hookName]) {
    if (!hookMatches(h, path, subject.namespace)) continue;
    const result = yield {
      callback: () => h.callback.call(getPluginContext(reg, h.pluginName), cbArgs),
      pluginName: h.pluginName,
      hookName,
      fallbackFile,
    };
    if (isPluginFailureResult(result)) return result;
    if (result != null) {
      // #1880 PR2: meta object → JSON string. native parseJsResult 가 string 으로 수신.
      // meta 는 object 일 때만 직렬화(Rollup 호환 — primitive meta 무시) + circular/BigInt 등
      // JSON.stringify throw 는 plugin failure 로 정규화 (safeSerializeSourceMap 과 동일 정책).
      let withMeta: unknown =
        typeof result === 'object'
          ? nativeHookResult(reg, hookName, h.pluginName, fallbackFile ?? '', result)
          : result;
      const rawMeta =
        typeof result === 'object' && result !== null
          ? (result as { meta?: unknown }).meta
          : undefined;
      if (rawMeta != null && typeof rawMeta === 'object') {
        let metaJson: string;
        try {
          metaJson = JSON.stringify(rawMeta);
        } catch (err) {
          return normalizePluginFailure(h.pluginName, hookName, err, fallbackFile);
        }
        withMeta = { ...(withMeta as object), meta: metaJson };
      }
      if (hookName === 'load' && typeof withMeta === 'object' && 'map' in (withMeta as object)) {
        const r = safeSerializeSourceMap((withMeta as { map?: unknown }).map);
        if (!r.ok) return normalizePluginFailure(h.pluginName, hookName, r.err, fallbackFile);
        return {
          ...(withMeta as object),
          ...(r.map != null ? { map: r.map } : { map: undefined }),
        };
      }
      return withMeta;
    }
  }
  if (isLoad && subject.pluginName !== undefined) {
    const message = 'no onLoad callback returned the contents of this module';
    return normalizePluginFailure(subject.pluginName, hookName, message, fallbackFile);
  }
  return null;
}

/** async runner — callback 을 await 하고 throw 는 normalize 한다. */
async function driveDispatchAsync(
  gen: Generator<HookCall, unknown, DispatchedHookResult>,
  ports: NativeHookPorts,
): Promise<unknown> {
  let r = gen.next();
  while (!r.done) {
    const call = r.value;
    const scope: HookScope = { ports };
    let value: DispatchedHookResult;
    try {
      value = await hookScope.run(scope, call.callback);
    } catch (err) {
      value = normalizePluginFailure(call.pluginName, call.hookName, err, call.fallbackFile);
    } finally {
      scope.ports = undefined;
      scope.context = scope.viteContext = undefined;
    }
    r = gen.next(value);
  }
  return r.value;
}

/** sync runner — Promise/thenable 반환은 plugin_error 로 즉시 변환. */
function driveDispatchSync(
  gen: Generator<HookCall, unknown, DispatchedHookResult>,
  ports: NativeHookPorts,
): unknown {
  let r = gen.next();
  while (!r.done) {
    const call = r.value;
    const scope: HookScope = { ports };
    let value: DispatchedHookResult;
    try {
      const raw = hookScope.run(scope, call.callback);
      if (isPromiseLike(raw)) {
        silenceUnsupportedSyncPromise(raw);
        value = syncPluginPromiseFailure(call.pluginName, call.hookName, call.fallbackFile);
      } else {
        value = raw;
      }
    } catch (err) {
      value = normalizePluginFailure(call.pluginName, call.hookName, err, call.fallbackFile);
    } finally {
      scope.ports = undefined;
      scope.context = scope.viteContext = undefined;
    }
    r = gen.next(value);
  }
  return r.value;
}

/**
 * plugins 배열을 처리하여 단일 dispatcher 함수를 생성한다.
 * dispatcher(hookName, arg1, arg2) → result | null
 */
function createPluginDispatcher(plugins: ZntcPlugin[]): PluginDispatcher {
  const reg = collectPluginRegistry(plugins);
  // 외부 async wrap 제거 — driveDispatchAsync 가 이미 Promise 반환. async 한 겹 더 씌우면
  // 매 호출마다 Promise 가 한 번 더 할당된다.
  const dispatcher = function dispatcher(
    hookName: string,
    arg1: unknown,
    arg2: string | null,
    getModuleInfo?: (id: string) => ManualChunksModuleInfo | null,
    resolve?: NativeResolveFn,
    emitFile?: NativeEmitFileFn,
    getFileName?: NativeGetFileNameFn,
  ) {
    return driveDispatchAsync(dispatchHook(reg, hookName, arg1, arg2), {
      getModuleInfo,
      resolve,
      emitFile,
      getFileName,
    });
  } as PluginDispatcher;
  dispatcher.takeLifecycleFailures = () => reg.lifecycleFailures.splice(0);
  dispatcher.takePluginWarnings = () => reg.pluginWarnings.splice(0);
  dispatcher.hasAstFunctionHooks = reg.astFunctionHooks.length > 0;
  return dispatcher;
}

/**
 * buildSync() 전용 dispatcher. dispatchHook generator 를 sync runner 로 driving —
 * Promise/thenable 반환은 즉시 plugin_error payload 로 변환된다.
 */
function createSyncPluginDispatcher(plugins: ZntcPlugin[]): SyncPluginDispatcher {
  const reg = collectPluginRegistry(plugins);
  // native 는 hook 호출 시 getModuleInfo / resolve / emitFile / getFileName 을 4~7번째
  // 인자로 넘긴다 (plugin_bridge.zig 의 callHookFull). 예전엔 sync dispatcher 가 이 넷을
  // 받지도 전달하지도 않아, buildSync 경로의 plugin 은 `this.resolve()` 가 없었다 —
  // 배열형 alias 가 치환 결과를 다시 해석하지 못해 확장자 없는 경로에서 멈췄다.
  const dispatcher = function dispatcher(
    hookName: string,
    arg1: unknown,
    arg2: string | null,
    getModuleInfo?: (id: string) => ManualChunksModuleInfo | null,
    resolve?: NativeResolveFn,
    emitFile?: NativeEmitFileFn,
    getFileName?: NativeGetFileNameFn,
  ) {
    return driveDispatchSync(dispatchHook(reg, hookName, arg1, arg2), {
      getModuleInfo,
      resolve,
      emitFile,
      getFileName,
    });
  } as SyncPluginDispatcher;
  dispatcher.takeLifecycleFailures = () => reg.lifecycleFailures.splice(0);
  dispatcher.takePluginWarnings = () => reg.pluginWarnings.splice(0);
  dispatcher.hasAstFunctionHooks = reg.astFunctionHooks.length > 0;
  return dispatcher;
}

/**
 * JS-only 옵션을 제거하고 NAPI에 전달할 옵션 객체를 생성한다.
 * write/outdir는 JS에서 처리, plugins는 dispatcher로 변환되므로 제거.
 * target/outfile은 Zig가 파싱하므로 그대로 전달.
 */
/**
 * Array 형태 alias (Vite `resolve.alias`, #2153) 를 onResolve plugin 으로 변환.
 * Zig native 는 array/RegExp alias 를 모르므로 host JS 에서 plugin hook 으로 위임 —
 * #1579 require.context 가 host RegExp 에 위임하는 것과 동일 패턴.
 *
 * 매칭 순서: array 순서대로 첫 매치 사용 (Vite/Webpack 동일).
 * - `find` 가 string 이면 exact + prefix 매칭 (`react` 매치는 `react/hooks` 도)
 * - `find` 가 RegExp 이면 `String.prototype.replace` 로 치환 ($1 capture group 등)
 */
function arrayAliasToPlugin(
  aliasArray: ReadonlyArray<{ find: string | RegExp; replacement: string }>,
): ZntcPlugin {
  return {
    name: 'zntc:array-alias',
    setup(build) {
      build.onResolve({ filter: /.*/ }, function (this: unknown, args) {
        for (const { find, replacement } of aliasArray) {
          let rewritten: string | null = null;
          if (find instanceof RegExp) {
            // `String.search` 는 RegExp.test 와 달리 `g`/`y` flag 의 lastIndex 를
            // mutate 하지 않는다 — 같은 alias entry 가 여러 import 에 반복 적용돼도 안전.
            if (args.path.search(find) !== -1) rewritten = args.path.replace(find, replacement);
          } else if (args.path === find || args.path.startsWith(find + '/')) {
            rewritten = args.path.replace(find, replacement);
          }
          if (rewritten === null) continue;

          // ⚠️ 치환 결과는 **아직 지정자다** — 확장자도 index 도 안 붙었다.
          // `{ path }` 를 그대로 돌려주면 native 가 "해석 완료된 최종 경로" 로 받아들여
          // `@/lib/value` → `<src>/lib/value` 에서 멈춘다 (확장자가 없으니
          // "No loader is configured for this file type"). object 형 alias 는 native
          // 안에서 치환 후 일반 해석을 이어가므로 이 문제가 없었다.
          //
          // native 해석기를 한 번 더 태운다 — `@rollup/plugin-alias` 가 `this.resolve()`
          // 로 하는 것과 같은 패턴이다. hook 컨텍스트에 주입되는 `resolve` 는 순수 path
          // resolution 이라 plugin resolveId 를 다시 타지 않는다 (무한 재귀 없음).
          const nativeResolve = nativePorts(this)?.resolve;
          if (typeof nativeResolve === 'function') {
            const resolved = nativeResolve(rewritten, join(args.resolveDir, 'importer'));
            if (resolved?.id) return { path: resolved.id, external: resolved.external };
          }
          // resolver 주입이 없는 경로 (lifecycle hook 등) 에서는 치환만 적용한다.
          // `replacement` 가 확장자까지 포함한 완전한 경로면 이대로도 맞는다.
          return { path: rewritten };
        }
        return null;
      });
    },
  };
}

// Array 형태 alias (#2153) 는 onResolve plugin 으로 변환해 user plugins 앞에 prepend —
// 다른 plugin 보다 먼저 매칭돼 alias 치환이 우선 적용된다 (Vite 동작).
function resolveDispatcher(options: BuildOptions, mode: 'sync'): SyncPluginDispatcher | null;
function resolveDispatcher(options: BuildOptions, mode?: 'async'): PluginDispatcher | null;
function resolveDispatcher(options: BuildOptions, mode: 'async' | 'sync' = 'async') {
  const arrayAlias = Array.isArray(options.alias) ? options.alias : null;
  const userPlugins = options.plugins ?? [];
  const allPlugins = arrayAlias ? [arrayAliasToPlugin(arrayAlias), ...userPlugins] : userPlugins;
  if (allPlugins.length === 0) return null;
  return mode === 'sync'
    ? createSyncPluginDispatcher(allPlugins)
    : createPluginDispatcher(allPlugins);
}

function isBrowserLikeBuildPlatform(platform: BuildOptions['platform'] | undefined): boolean {
  return platform === undefined || platform === 'browser' || platform === 'react-native';
}

function withDefaultBuildDefines(options: BuildOptions): Record<string, string> | undefined {
  const define = { ...options.define };
  const browserLike = isBrowserLikeBuildPlatform(options.platform) || options.minifySyntax === true;

  if (browserLike && define['process.env.NODE_ENV'] === undefined) {
    define['process.env.NODE_ENV'] = options.devMode ? '"development"' : '"production"';
  }
  if (options.platform === 'react-native' && define.__DEV__ === undefined) {
    define.__DEV__ = options.devMode ? 'true' : 'false';
  }

  return Object.keys(define).length > 0 ? define : undefined;
}

/**
 * #3803 — `BuildOptionsCommon` 의 watch-only 옵션이 build()/buildSync() 에 silent 무시되는
 * 위험을 stderr warn 으로 surface. 사용자가 잘못 호출했을 때 디버깅 도움.
 */
function warnIfWatchOnlyOption(options: BuildOptions, fnName: string): void {
  if (options.skipInitialOutput) {
    console.warn(
      `@zntc/core: ${fnName}() does not honor skipInitialOutput (watch()-only option). It is silently ignored. If you meant to use this with a separate build, call watch() instead.`,
    );
  }
}

function withDefaultAppBuildDefines(options: AppBuildOptions): Record<string, string> | undefined {
  const define = { ...options.define };
  if (define['process.env.NODE_ENV'] === undefined) {
    define['process.env.NODE_ENV'] =
      (options.mode ?? 'production') === 'production' ? '"production"' : '"development"';
  }
  return define;
}

function prepareNapiOptions(options: BuildOptions): {
  napiOptions: Record<string, unknown>;
  cleanup: () => void;
} {
  const napiOptions: Record<string, unknown> = { ...options };
  // rnVersion 검증 — native parseRnVersion 과 *정확히* 동일 문법으로 맞춤(불일치 시 NAPI 가
  // 잘못된 값을 silent 하게 blunt 프리셋으로 흘려보냄). 연산자? major.minor[.patch...],
  // 공백은 space/tab 만(\n/\r 거부), major/minor 는 u16(≤65535) 범위.
  if (typeof options.rnVersion === 'string') {
    const m = /^[ \t]*(?:>=|<=|==|>|<)?[ \t]*(\d+)\.(\d+)(?:\.\d+)*[ \t]*$/.exec(options.rnVersion);
    if (!m || Number(m[1]) > 65535 || Number(m[2]) > 65535) {
      throw new Error(
        `Invalid rnVersion '${options.rnVersion}' (expected e.g. '0.74', '>=0.74', '<=0.84', '==0.76')`,
      );
    }
    if (options.platform === 'node' || options.platform === 'neutral') {
      throw new Error(
        `rnVersion conflicts with platform: '${options.platform}' (rnVersion implies react-native)`,
      );
    }
  }
  const define = withDefaultBuildDefines(options);
  if (define) napiOptions.define = define;
  delete napiOptions.write;
  delete napiOptions.outdir;
  delete napiOptions.plugins;
  // Array 형태 alias 는 plugin 으로 위임. NAPI 로 전달하면 Zig 가
  // Record 형태만 받으므로 type mismatch — 명시 삭제.
  if (Array.isArray(napiOptions.alias)) delete napiOptions.alias;
  // manualChunks 는 `_manualChunks` 전용 슬롯으로 재전달 (plugin dispatcher 패턴).
  // napi_entry.zig 가 TSFN 으로 감싸 Zig resolver 로 변환.
  delete napiOptions.manualChunks;
  if (options.manualChunks) {
    napiOptions._manualChunks = options.manualChunks;
  }
  // PR-plumb (#3318): Module Federation. nested record(name/exposes/remotes/
  // shared/shareScope/shareStrategy)를 NAPI 로 깊게 직렬화하는 대신 JSON
  // string `mfRaw` 로 전달(transport 는 `tsconfigRaw` 와 동형 — JSON string
  // over NAPI). Zig NAPI 는 native CLI(applyZntcConfigJson)와 **동일 단일
  // 소스**(`mf_options.fromDto` + std.json `MfConfigDto`/`validateMf`)로
  // 파싱 — silent drift 봉인.
  delete napiOptions.mf;
  if (options.mf) {
    napiOptions.mfRaw = JSON.stringify(options.mf);
  }
  // blockList: RegExp는 .source로 추출해 string[]으로 넘긴다 (NAPI는 string만).
  if (options.blockList) {
    napiOptions.blockList = options.blockList.map((p) => {
      if (p instanceof RegExp) return p.source;
      if (typeof p === 'string') return p;
      throw new TypeError(`blockList entries must be RegExp or string, got ${typeof p}`);
    });
  }
  // browserslist → unsupported bitmask. transpile과 동일한 resolveUnsupported 재사용.
  if (options.browserslist) {
    napiOptions.unsupported = resolveUnsupported({ browserslist: options.browserslist });
    delete napiOptions.browserslist;
  }
  // 엔진 이름 타겟(`safari11`)은 NAPI 의 `target` 이 ES 버전만 받으므로 비트마스크로 환산해
  // 넘긴다. 예전엔 그냥 지워서 **다운레벨이 조용히 사라졌다**(#4602).
  // `browserslist` 가 이미 `unsupported` 를 채웠으면 그쪽이 우선 — 명시가 더 구체적이다.
  if (options.target && !isEsTarget(options.target)) {
    if (napiOptions.unsupported === undefined) {
      napiOptions.unsupported = ensureNative().targetToUnsupported(options.target);
    }
    delete napiOptions.target;
  }
  // compiler.styledComponents / compiler.emotion → flat NAPI fields.
  // boolean 또는 객체 (세밀 제어 옵션). 현재 인식 객체 옵션: ssr.
  delete napiOptions.compiler;
  const sc = options.compiler?.styledComponents;
  if (sc !== undefined && sc !== false) {
    napiOptions.styledComponents = true;
    if (typeof sc === 'object') {
      if (sc.ssr === false) napiOptions.styledComponentsSsr = false;
      if (sc.minify === true) napiOptions.styledComponentsMinify = true;
      if (sc.fileName === false) napiOptions.styledComponentsFileName = false;
      if (sc.pure === true) napiOptions.styledComponentsPure = true;
      if (typeof sc.namespace === 'string' && sc.namespace.length > 0) {
        napiOptions.styledComponentsNamespace = sc.namespace;
      }
      if (Array.isArray(sc.meaninglessFileNames)) {
        napiOptions.styledComponentsMeaninglessFileNames = sc.meaninglessFileNames;
      }
      if (Array.isArray(sc.topLevelImportPaths)) {
        napiOptions.styledComponentsTopLevelImportPaths = sc.topLevelImportPaths;
      }
      if (sc.cssProp === true) napiOptions.styledComponentsCssProp = true;
    }
  }
  const em = options.compiler?.emotion;
  if (em !== undefined && em !== false) {
    napiOptions.emotion = true;
    if (typeof em === 'object') {
      // autoLabel: string ("never"|"always"|"dev-only") 또는 boolean (legacy false=never).
      // 누락 시 NAPI 측 default `.always`.
      if (em.autoLabel === false) {
        napiOptions.emotionAutoLabel = 'never';
      } else if (em.autoLabel === true) {
        napiOptions.emotionAutoLabel = 'always';
      } else if (typeof em.autoLabel === 'string') {
        napiOptions.emotionAutoLabel = em.autoLabel;
      }
      if (em.sourceMap === true) napiOptions.emotionSourceMap = true;
      if (typeof em.labelFormat === 'string' && em.labelFormat.length > 0) {
        napiOptions.emotionLabelFormat = em.labelFormat;
      }
      const extras = collectEmotionImportMapExtras(em.importMap);
      if (extras.css.length > 0) napiOptions.emotionExtraCssSources = extras.css;
      if (extras.styled.length > 0) napiOptions.emotionExtraStyledSources = extras.styled;
    }
  }
  const runtimePolyfills = applyRuntimePolyfillsToNapiOptions(napiOptions, {
    entryPoints: options.entryPoints,
    platform: options.platform,
    target: options.target,
    browserslist: options.browserslist,
    runtimePolyfills: options.runtimePolyfills,
    coreJs: options.coreJs,
    runBeforeMain: options.runBeforeMain,
    resolveExtensions: options.resolveExtensions,
  });
  return { napiOptions, cleanup: runtimePolyfills.cleanup };
}

/**
 * babel-plugin-emotion `importMap.canonicalImport[0]` 의 css 분류 패키지 목록.
 * Zig 측 `EMOTION_CSS_SOURCES` (`src/transformer/transformer/emotion.zig`) 와 동기화.
 */
const EMOTION_CSS_CANONICAL_SOURCES: ReadonlySet<string> = new Set([
  '@emotion/react',
  '@emotion/css',
  '@emotion/core',
  '@emotion/native',
  '@emotion/primitives',
  '@emotion/primitives-core',
]);

/**
 * babel-plugin-emotion `importMap` 의 vendored re-export 케이스를 ZNTC 의 단순화된
 * `extraCssSources` / `extraStyledSources` array 로 collapse.
 *
 * 같은 source 안에 styled / css canonicalImport 가 섞여 있으면 양쪽에 모두 등록.
 * import 인식이 source 단위라 alias-by-alias 라우팅은 미지원 — 흔치 않은 케이스라 의도적
 * 단순화 (babel parity).
 */
function collectEmotionImportMapExtras(importMap: EmotionOptions['importMap']): {
  css: string[];
  styled: string[];
} {
  const css = new Set<string>();
  const styled = new Set<string>();
  if (!importMap) return { css: [], styled: [] };
  for (const [source, locals] of Object.entries(importMap)) {
    for (const spec of Object.values(locals)) {
      const [pkg, exportName] = spec.canonicalImport;
      if (pkg === '@emotion/styled' && exportName === 'default') {
        styled.add(source);
      } else if (EMOTION_CSS_CANONICAL_SOURCES.has(pkg)) {
        css.add(source);
      }
    }
  }
  return { css: [...css], styled: [...styled] };
}

/**
 * CSS 출력 파일을 Lightning CSS로 후처리한다 (minify, 프리픽스 등).
 * lightningcss가 설치되어 있지 않으면 원본 그대로 반환.
 */
function postProcessCssOutputs(result: BuildResult, options: BuildOptions): void {
  if (!options.minify) return;

  // lightningcss 는 optionalDependencies — 런타임에만 로드하므로 타입을 any 로.
  // `typeof import("lightningcss")` 를 쓰면 tsc strict 모드에서 모듈 resolution 이
  // 실패해 소비자측 `tsc --emitDeclarationOnly` 가 깨짐. 이 함수 내부만 영향.
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  let lcss: any;
  try {
    lcss = require('lightningcss');
  } catch {
    return; // lightningcss 미설치 — raw CSS 그대로 반환
  }

  for (const file of result.outputFiles) {
    if (!file.path.endsWith('.css')) continue;
    try {
      const transformed = lcss.transform({
        code: file.contents,
        minify: true,
        filename: file.path,
      });
      // lightningcss 결과는 Buffer (Uint8Array). attachTextGetter 가 reference
      // 비교로 cached text 를 자동 invalidate.
      file.contents = transformed.code;
    } catch {
      // CSS 변환 실패 시 원본 유지
    }
  }
}

/**
 * 단일 출력 파일의 디스크 경로를 결정한다(순수 함수 — 단위 테스트용 분리).
 *
 * outfile 모드에선 메인 번들(`bundle.js`)을 outfile 로, 그 짝 sourcemap(`bundle.js.map`)을
 * `outfile.map` 으로 보낸다. **메인 map 에만 특정**(`=== 'bundle.js.map'`) — 과거 `endsWith('.map')`
 * 광범위 매칭은 메인이 아닌 map(다중 청크 등)도 같은 `outfile.map` 으로 보내 덮어썼다. 그 외
 * 파일은 outdir 또는 outfile 옆에 상대 경로를 유지한다. 둘 다 없으면 cwd 기준이다.
 *
 * @internal
 */
export function resolveOutputPath(
  filePath: string,
  opts: { outfileResolved: string | null; outdir?: string; primaryPath?: string },
): string {
  const { outfileResolved, outdir, primaryPath = 'bundle.js' } = opts;
  if (outfileResolved && filePath === primaryPath) return outfileResolved;
  if (outfileResolved && filePath === `${primaryPath}.map`) return `${outfileResolved}.map`;
  if (outdir) return join(resolve(outdir), filePath);
  // Worker URLs and other sibling assets are relative to the emitted entry.
  if (outfileResolved) return resolve(dirname(outfileResolved), filePath);
  return resolve(filePath);
}

/**
 * write/outdir/outfile 옵션에 따라 빌드 결과를 디스크에 기록한다.
 */
function writeOutputFiles(result: BuildResult, options: BuildOptions): void {
  if (result.hasErrors === true || result.errors.length > 0) return;
  const shouldWrite = options.write ?? (options.outdir != null || options.outfile != null);
  if (!shouldWrite) return;

  writeOutputArtifacts(result.outputFiles, options, 'bundle.js', buildInputs(result));
}

/** All disk inputs, including native results produced by older bindings. */
export function buildInputs(result: BuildResult): string[] {
  return [
    ...new Set([
      ...(result.modulePaths ?? []),
      ...(result.protectedInputs ?? []),
      ...(result.lazySeeds ?? []).map((s) => s.path),
    ]),
  ];
}

type OutputSettings = Pick<
  BuildOptions,
  'entryPoints' | 'outfile' | 'outdir' | 'allowOverwrite'
> & {
  clean?: boolean;
  _configInputs?: string[];
  _protectedInputs?: string[];
  _onWrite?: (dest: string) => void;
};
type PendingFile = { dest: string; root: string } & ({ contents: Uint8Array } | { source: string });
type OutputBatch = {
  files: PendingFile[];
  inputs: string[];
  allowOverwrite: boolean;
  cleanRoot?: string;
};

function planOutputs(
  files: readonly Pick<OutputFile, 'path' | 'contents'>[],
  options: OutputSettings,
  primaryPath: string,
  inputs: readonly string[],
  metadata?: { path: string; contents: Uint8Array },
): OutputBatch {
  const { outfile, outdir } = options;
  if (outfile?.endsWith('/') || outfile?.endsWith(sep)) {
    throw new Error(`@zntc/core: expected an output file, got directory '${outfile}'`);
  }
  const outfileResolved = outfile ? resolve(outfile) : null;
  const root = outdir ? resolve(outdir) : outfileResolved ? dirname(outfileResolved) : resolve('.');
  const pending = files.map(({ path, contents }) => {
    const dest = resolveOutputPath(path, { outfileResolved, outdir, primaryPath });
    const explicit = outfileResolved && (path === primaryPath || path === `${primaryPath}.map`);
    if (!explicit) {
      const rel = relative(root, dest);
      if (
        !rel ||
        isAbsolute(path) ||
        isAbsolute(rel) ||
        rel === '..' ||
        rel.startsWith('..' + sep)
      ) {
        throw new Error(`@zntc/core: output path '${path}' escapes the output directory`);
      }
    }
    return { dest, root: explicit ? '-' : root, contents };
  });
  if (metadata) {
    if (metadata.path.endsWith('/') || metadata.path.endsWith(sep))
      throw new Error('expected a metafile path');
    pending.push({ dest: resolve(metadata.path), root: '-', contents: metadata.contents });
  }
  return {
    files: pending,
    inputs: [
      ...options.entryPoints,
      ...inputs,
      ...(options._configInputs ?? []),
      ...(options._protectedInputs ?? []),
    ],
    allowOverwrite: options.allowOverwrite === true,
    cleanRoot: options.clean && outdir ? resolve(outdir) : undefined,
  };
}

function diskNative() {
  const binding = ensureNative();
  if (typeof binding.validateOutputPaths !== 'function') {
    throw new Error(
      '@zntc/core: disk writes require a matching native addon with validateOutputPaths',
    );
  }
  return binding as NativeModule & Required<Pick<NativeModule, 'validateOutputPaths'>>;
}

function validateOutputs(batch: OutputBatch): void {
  const { files, inputs, allowOverwrite, cleanRoot } = batch;
  if (!files.length) return;
  // A multi-format batch also contains graph inputs from formats kept in memory.
  // Exclude virtual module IDs only after gathering every format's dependencies.
  // An embedded NUL in a disk path must still fail native validation.
  const diskInputs = new Set<string>();
  for (const path of inputs) {
    if (path !== '' && !path.startsWith('\0')) diskInputs.add(path);
  }
  diskNative().validateOutputPaths({
    inputs: [...diskInputs],
    outputs: files.map((f) => f.dest),
    roots: files.map((f) => f.root),
    allowOverwrite,
    cleanRoot,
  });
}

/** @internal Check a web adapter's pending outputs without creating directories. */
export function validateOutputArtifacts(
  files: readonly Pick<OutputFile, 'path' | 'contents'>[],
  options: OutputSettings,
): void {
  validateOutputs(planOutputs(files, options, 'bundle.js', []));
}

function publishOutputs(batch: OutputBatch, onWrite?: (dest: string) => void): void {
  const { files, cleanRoot } = batch;
  if (!files.length) return;
  validateOutputs(batch);
  if (cleanRoot) rmSync(cleanRoot, { recursive: true, force: true });
  const createdDirs = new Set<string>();
  for (const file of files) {
    const { dest } = file;
    const dir = dirname(dest);
    if (!createdDirs.has(dir)) {
      mkdirSync(dir, { recursive: true });
      createdDirs.add(dir);
    }
    if ('source' in file) copyFileSync(file.source, dest);
    else writeFileSync(dest, file.contents);
    onWrite?.(dest);
  }
}

/** Shared disk adapter for the JS CLI and the build API. @internal */
export function writeOutputArtifacts(
  files: readonly Pick<OutputFile, 'path' | 'contents'>[],
  options: OutputSettings,
  primaryPath = 'bundle.js',
  inputs: readonly string[] = [],
  metadata?: { path: string; contents: Uint8Array },
  auxiliary: readonly PendingFile[] = [],
): void {
  const batch = planOutputs(files, options, primaryPath, inputs, metadata);
  for (const file of auxiliary) {
    if ('source' in file) {
      if (!existsSync(file.source))
        throw new Error(`registered RN asset file not found: ${file.source}`);
      batch.inputs.push(file.source);
    }
    batch.files.push(file);
  }
  publishOutputs(batch, options._onWrite);
}

/**
 * Runs bundling asynchronously. Does not block the event loop.
 * Promise/async hooks of JS plugins are supported in this function.
 *
 * Plugin lifecycle call order: buildStart → (NAPI build) → buildEnd → write →
 * closeBundle.
 * `buildEnd` is called even on NAPI failure, with the error argument passed
 * (same as Rollup).
 * `closeBundle` is called only on a successful write.
 */
export async function build(options: BuildOptions): Promise<BuildResult> {
  ensureNative();
  if (!options.entryPoints?.length) throw new Error('@zntc/core: entryPoints is required');
  validateTsConfigRaw(options.tsconfigRaw);
  warnIfWatchOnlyOption(options, 'build');

  if (options.output && options.output.length >= 2) {
    return buildMultiFormat(options);
  }

  return buildSingle(options);
}

async function buildSingle(
  options: BuildOptions,
  afterWrite?: Array<(result: BuildResult) => Promise<void>>,
): Promise<BuildResult> {
  const n = ensureNative();
  const { napiOptions, cleanup } = prepareNapiOptions(options);
  const dispatcher = resolveDispatcher(options);
  if (dispatcher) napiOptions._pluginDispatcher = dispatcher;

  // lifecycle hook (#2156): buildStart / buildEnd 는 native bundler 가 dispatch (single source).
  // JS 측에서 별도 호출 시 이중 발화. 단 closeBundle 은 Rollup 의미 ("write 완료 후") 보존을
  // 위해 writeOutputFiles 다음에 JS layer 가 직접 호출 — native bundle() 끝 시점은 contents
  // 결정 직후라 disk write *전* 이므로 closeBundle 자리 부적합.
  try {
    const result: BuildResult = wrapOutputFiles(await n.build(napiOptions));
    if (dispatcher) {
      collectPluginDiagnostics(result, dispatcher);
    }

    postProcessCssOutputs(result, options);
    writeOutputFiles(result, options);

    if (dispatcher) {
      const close = async (target: BuildResult) => {
        await dispatcher('closeBundle', undefined, null);
        collectPluginDiagnostics(target, dispatcher);
      };
      if (afterWrite) afterWrite.push(close);
      else await close(result);
    }
    return result;
  } finally {
    cleanup();
  }
}

/**
 * Runs bundling synchronously.
 * JS plugins support only sync hooks. Promise/async hooks fail with a
 * plugin_error.
 */
export function buildSync(options: BuildOptions): BuildResult {
  const n = ensureNative();
  if (!options.entryPoints?.length) throw new Error('@zntc/core: entryPoints is required');
  validateTsConfigRaw(options.tsconfigRaw);
  warnIfWatchOnlyOption(options, 'buildSync');

  const { napiOptions, cleanup } = prepareNapiOptions(options);
  const dispatcher = resolveDispatcher(options, 'sync');
  if (dispatcher) napiOptions._pluginDispatcherSync = dispatcher;
  try {
    const result: BuildResult = wrapOutputFiles(n.buildSync(napiOptions));
    if (dispatcher) {
      collectPluginDiagnostics(result, dispatcher);
    }
    postProcessCssOutputs(result, options);
    writeOutputFiles(result, options);
    if (dispatcher) {
      dispatcher('closeBundle', undefined, null);
      collectPluginDiagnostics(result, dispatcher);
    }
    return result;
  } finally {
    cleanup();
  }
}

/// rollup-style per-output options. `BuildInstance.write/generate` 호출 시 input 옵션과
/// merge 되어 native 호출. 미지정 필드는 base BuildOptions 의 값을 사용.
export interface OutputOptions {
  format?: 'esm' | 'cjs' | 'iife' | 'umd' | 'amd';
  dir?: string;
  file?: string;
  /// IIFE/UMD/AMD external → factory param 이름. rollup `output.globals` 호환.
  globals?: Record<string, string>;
}

/// rollup/rolldown 스타일 build instance. `await zntc(options)` 로 생성, `.write(output)` /
/// `.generate(output)` 다회 호출 후 `.close()`. multi-format 빌드 패턴 우선, lifecycle
/// 훅 (watch/incremental 후속) 의 anchor.
///
/// 주의: 현재 native 측 graph cache 미보유 — `.write()` 매 호출이 graph 재빌드. multi-format
/// 효율 우선이면 `build({ output: [...] })` (esbuild-style) 사용.
export class BuildInstance {
  #base: BuildOptions;
  #closed: boolean = false;
  constructor(base: BuildOptions) {
    this.#base = base;
  }
  get closed(): boolean {
    return this.#closed;
  }
  async write(output: OutputOptions = {}): Promise<BuildResult> {
    this.#assertOpen();
    return build(mergeOutput(this.#base, output));
  }
  async generate(output: OutputOptions = {}): Promise<BuildResult> {
    this.#assertOpen();
    return build({ ...mergeOutput(this.#base, output), write: false } as BuildOptions);
  }
  async close(): Promise<void> {
    this.#closed = true;
  }
  #assertOpen(): void {
    if (this.#closed) throw new Error('@zntc/core: BuildInstance is closed');
  }
}

function mergeOutput(base: BuildOptions, out: OutputOptions): BuildOptions {
  const merged: any = { ...base };
  if (out.format !== undefined) merged.format = out.format;
  if (out.dir !== undefined) merged.outdir = out.dir;
  if (out.file !== undefined) merged.outfile = out.file;
  if (out.globals !== undefined) merged.globals = out.globals;
  return merged as BuildOptions;
}

/// rollup/rolldown 스타일 entry — `zntc(input).write(output).close()`. Graph 재사용은
/// 향후 native ScanStageCache 도입 시 추가 (현재는 매 write 가 graph 재빌드).
export async function zntc(options: BuildOptions): Promise<BuildInstance> {
  if (!options.entryPoints?.length) throw new Error('@zntc/core: entryPoints is required');
  validateTsConfigRaw(options.tsconfigRaw);
  return new BuildInstance(options);
}

/// esbuild-style `build({output:[...]})` sugar — internal 으로 format 별 build() N회 호출 후
/// outputsByFormat 으로 묶음. PR-I (#3561) 진입점. graph 재사용은 별도 epic.
async function buildMultiFormat(options: BuildOptions): Promise<BuildResult> {
  const outputs = options.output!;
  const { output: _omit, ...baseOpts } = options as BuildOptions & { output?: OutputOptions[] };

  const aggregated: BuildResult = {
    hasErrors: false,
    hasBlockingErrors: false,
    outputFiles: [],
    errors: [],
    warnings: [],
    outputsByFormat: [],
  };

  const batch: OutputBatch = {
    files: [],
    inputs: [],
    allowOverwrite: options.allowOverwrite === true,
  };
  const afterWrite: Array<(result: BuildResult) => Promise<void>> = [];
  for (const cfg of outputs) {
    const merged = mergeOutput(baseOpts as BuildOptions, cfg);
    const r = await buildSingle({ ...merged, write: false }, afterWrite);
    for (const path of buildInputs(r)) batch.inputs.push(path);
    if (merged.write ?? (merged.outdir != null || merged.outfile != null)) {
      const plan = planOutputs(r.outputFiles, merged, 'bundle.js', []);
      for (const file of plan.files) batch.files.push(file);
      for (const path of plan.inputs) batch.inputs.push(path);
    }
    aggregated.hasErrors ||= r.hasErrors === true || r.errors.length > 0;
    aggregated.hasBlockingErrors ||=
      r.hasBlockingErrors ?? r.errors.some((e) => e.code !== 'unresolved_import');
    aggregated.errors.push(...r.errors);
    aggregated.warnings.push(...r.warnings);
    aggregated.outputsByFormat!.push({
      format: ensureNative().outputFormat(merged),
      outputFiles: r.outputFiles,
    });
  }

  if (!aggregated.hasErrors) publishOutputs(batch);
  for (const close of afterWrite) await close(aggregated);
  // backward-compat: 첫 entry 의 결과를 outputFiles 에 alias.
  if (aggregated.outputsByFormat!.length > 0) {
    aggregated.outputFiles = aggregated.outputsByFormat![0].outputFiles;
  }

  return aggregated;
}

// Snapshot values are sent as own entries, including empty strings. Direct API
// calls use the live process environment for overrides of declared keys only.
function appEnvironment(options: AppBuildOptions | AppDevPrepareOptions) {
  return options._envValues === undefined
    ? { _shell: process.env }
    : { _envValues: Object.entries(options._envValues) };
}

export function buildAppSync(options: AppBuildOptions = {}): BuildResult {
  const n = diskNative();
  validateTsConfigRaw(options.tsconfigRaw);

  // plugins 는 JS-only — napi 로 spread 시 closure marshalling 비용/타입 mismatch
  // 잠재. 명시 strip (prepareNapiOptions 와 동일 정책).
  const { publicDir, compiler, plugins: _plugins, ...rest } = options;
  void _plugins;
  // JS plugin dispatcher — bundle pipeline 의 `buildSync` 와 동일 패턴.
  // resolveDispatcher 가 옵션의 plugins 를 native 가 호출할 sync dispatcher 로
  // wrap. 미지정 시 plugin 없는 build (#2538 4-4 PR-1).
  const dispatcher = resolveDispatcher(options as unknown as BuildOptions, 'sync');
  const napiOptions: Record<string, unknown> = {
    ...rest,
    ...appEnvironment(options),
    define: withDefaultAppBuildDefines(options),
    ...(publicDir === false
      ? { disablePublicDir: true }
      : publicDir !== undefined
        ? { publicDir }
        : {}),
    // compiler.* → flat NAPI fields. `prepareNapiOptions` 와 동일 변환을 한 곳에서.
    ...buildCompilerNapiFields(compiler),
  };
  if (dispatcher) napiOptions._pluginDispatcherSync = dispatcher;
  // buildSync 와 동일한 lifecycle 후처리: native 호출 후 takeLifecycleFailures /
  // takePluginWarnings 동기화 + closeBundle 발화 (NapiPluginAdapter.closeBundle 는
  // null 이라 native 가 자체 호출 X — JS dispatcher 가 직접 발화해야 user plugin
  // 의 closeBundle hook 이 동작).
  const result: BuildResult = wrapOutputFiles(n.buildAppSync(napiOptions));
  if (dispatcher) {
    collectPluginDiagnostics(result, dispatcher);
    // A build that is about to be repeated has written no bundle.
    if (!options._unpreparedStyles?.length) dispatcher('closeBundle', undefined, null);
    collectPluginDiagnostics(result, dispatcher);
  }
  return result;
}

/// `compiler.styledComponents` / `compiler.emotion` (boolean / 객체 form) 를 평면 NAPI
/// 필드로 변환. `prepareNapiOptions` (buildSync) 와 `buildAppSync` 양쪽이 공유.
function buildCompilerNapiFields(compiler: AppBuildOptions['compiler']): Record<string, unknown> {
  const out: Record<string, unknown> = {};

  const sc = compiler?.styledComponents;
  if (sc !== undefined && sc !== false) out.styledComponents = true;
  if (typeof sc === 'object') {
    if (sc.ssr === false) out.styledComponentsSsr = false;
    if (sc.minify === true) out.styledComponentsMinify = true;
    if (sc.fileName === false) out.styledComponentsFileName = false;
    if (sc.pure === true) out.styledComponentsPure = true;
    if (typeof sc.namespace === 'string' && sc.namespace.length > 0) {
      out.styledComponentsNamespace = sc.namespace;
    }
    if (Array.isArray(sc.meaninglessFileNames)) {
      out.styledComponentsMeaninglessFileNames = sc.meaninglessFileNames;
    }
    if (Array.isArray(sc.topLevelImportPaths)) {
      out.styledComponentsTopLevelImportPaths = sc.topLevelImportPaths;
    }
    if (sc.cssProp === true) out.styledComponentsCssProp = true;
  }

  const em = compiler?.emotion;
  if (em !== undefined && em !== false) out.emotion = true;
  if (typeof em === 'object') {
    if (em.autoLabel === false) out.emotionAutoLabel = 'never';
    else if (em.autoLabel === true) out.emotionAutoLabel = 'always';
    else if (typeof em.autoLabel === 'string') out.emotionAutoLabel = em.autoLabel;
    if (em.sourceMap === true) out.emotionSourceMap = true;
    if (typeof em.labelFormat === 'string' && em.labelFormat.length > 0) {
      out.emotionLabelFormat = em.labelFormat;
    }
    const extras = collectEmotionImportMapExtras(em.importMap);
    if (extras.css.length > 0) out.emotionExtraCssSources = extras.css;
    if (extras.styled.length > 0) out.emotionExtraStyledSources = extras.styled;
  }

  return out;
}

export function prepareAppDevSync(options: AppDevPrepareOptions = {}): AppDevPrepareResult {
  const n = diskNative();
  const { publicDir, ...rest } = options;
  return n.prepareAppDevSync({
    ...rest,
    ...appEnvironment(options),
    ...(publicDir === false
      ? { disablePublicDir: true }
      : publicDir !== undefined
        ? { publicDir }
        : {}),
  });
}

/**
 * Releases resources (the NAPI module is released automatically on process
 * exit). Kept for API compatibility.
 */
export function close(): void {
  native = null;
}

// ─── Benchmark API (CLI `zntc bench` 의 NAPI 대응) ───

/**
 * Benchmark options. One of `source` or `file` must be specified.
 */
export interface BenchmarkOptions {
  /** Source code string (one of this or file). */
  source?: string;
  /** File path (one of this or source). */
  file?: string;
  /** filename (used together with source, for extension detection). */
  filename?: string;
  /**
   * List of profile categories to measure (required, non-empty).
   * e.g. `["parse"]`, `["scan", "parse", "transform"]`, `["transform.jsx"]`.
   * `all` / `none` are not allowed — concrete phase names only.
   */
  phases: string[];
  /** Number of iterations (default 100). */
  iterations?: number;
  /** Warmup iterations (default 10). */
  warmup?: number;
}

/**
 * Statistics for a single phase (all values in ms).
 */
export interface BenchmarkPhaseStats {
  samples: number;
  mean_ms: number;
  median_ms: number;
  p95_ms: number;
  p99_ms: number;
  min_ms: number;
  max_ms: number;
  stddev_ms: number;
}

/**
 * Benchmark result — statistics per category specified in the `phases` option.
 */
export interface BenchmarkResult {
  phases: Record<string, BenchmarkPhaseStats>;
}

/**
 * Runs a specific phase N times and returns statistics
 * (mean/median/p95/p99/stddev/min/max).
 *
 * The NAPI counterpart of CLI `zntc bench --phase=...` — uses the same engine.
 *
 * @example
 * ```ts
 * import { benchmark } from "@zntc/core";
 *
 * const result = benchmark({
 *   file: "./src/App.tsx",
 *   phases: ["parse"],
 *   iterations: 100,
 * });
 * console.log(result.phases.parse.mean_ms);  // 42.3
 * ```
 */
export function benchmark(options: BenchmarkOptions): BenchmarkResult {
  if (!options.source && !options.file) {
    throw new Error("@zntc/core.benchmark: 'source' or 'file' is required");
  }
  if (!Array.isArray(options.phases) || options.phases.length === 0) {
    throw new Error("@zntc/core.benchmark: 'phases' must be a non-empty string array");
  }
  return ensureNative().benchmark({
    source: options.source,
    file: options.file,
    filename: options.filename ?? 'input.js',
    phases: options.phases,
    iterations: options.iterations ?? 100,
    warmup: options.warmup ?? 10,
  });
}

// ─── Vite/Rollup 플러그인 어댑터 ───

/**
 * Converts a Rollup/Vite-style plugin into a ZNTC plugin.
 *
 * @example
 * ```ts
 * import { vitePlugin } from "@zntc/core";
 *
 * const result = await build({
 *   entryPoints: ["src/index.ts"],
 *   plugins: [
 *     vitePlugin({
 *       name: "my-rollup-plugin",
 *       resolveId(source) { ... },
 *       load(id) { ... },
 *       transform(code, id) { ... },
 *     }),
 *   ],
 * });
 * ```
 */

type MaybePromise<T> = T | Promise<T>;

/** vite 4+ 신형 hook object. plugin 작성자가 hook 단위로 filter 를 선언하는 형식.
 *  ZNTC 는 현재 filter 를 native 단계에서 활용하지 않고 handler 만 추출해 호출한다. */
type HookObject<F extends (...args: never[]) => unknown> = {
  filter?: unknown;
  order?: 'pre' | 'post' | null;
  handler: F;
};

type Hook<F extends (...args: never[]) => unknown> = F | HookObject<F>;

function extractHandler<F extends (...args: never[]) => unknown>(
  hook: Hook<F> | undefined,
): F | undefined {
  if (hook == null) return undefined;
  if (typeof hook === 'function') return hook;
  if (typeof hook === 'object' && typeof (hook as HookObject<F>).handler === 'function') {
    return (hook as HookObject<F>).handler;
  }
  return undefined;
}

export interface RollupPluginContext {
  /** Throw an error from within the plugin. Rollup `this.error`-compatible. */
  error(error: unknown): never;
  /** Print a warning to the console. Rollup `this.warn`-compatible — does not stop the build. */
  warn(message: unknown): void;
  /** Register an additional file to watch in watch mode. Currently a no-op (graph mutation not supported). */
  addWatchFile(id: string): void;
  /** Module resolve (Rollup `this.resolve` 호환, #1880 PR4). async build() 의 resolveId/load/transform
   * hook 에서 native resolver(순수 path resolution)로 해석 → `{ id, external }` 또는 null(미해결).
   * `options`(skipSelf 등)는 현재 no-op (native resolver 가 plugin 을 재진입하지 않아 skipSelf 자명 충족).
   * 그 외 hook / buildSync / vitePlugin() 어댑터에서는 throw. */
  resolve(
    source: string,
    importer?: string | null,
    options?: unknown,
  ): Promise<{ id: string; external?: boolean } | null>;
  /** Emit an additional asset (Rollup `this.emitFile` 호환, #1880 PR5/6). async build() 의
   * resolveId/load/transform hook 에서 `{ type: 'asset', fileName | name, source }` 를 emit →
   * reference id 반환, 해당 asset 은 `result.outputFiles` 에 나타난다. `fileName` 은 그대로,
   * `name` 은 source hash 로 파일명 자동 생성(file/copy loader 와 동일 `assetNames` 패턴).
   * vitePlugin() 어댑터의 resolveId/load/transform hook 에서도 동작(#1880 PR7).
   * `{ type: 'chunk', id }` 는 id(이미 graph 에 있는 모듈)를 별도 chunk 로 분리(#1880 PR7-2b-i,
   * splitting:true). 신규 모듈 chunk emit 은 미지원(build 진단). 그 외 hook / buildSync 는 throw.
   * **반드시 hook 본문에서 동기적으로 호출**해야 한다 — `await` 이후나 detached promise 에서
   * 호출하면 EmitStore 수명을 벗어나 asset 이 누락되거나 정의되지 않은 동작이 된다 (follow-up). */
  emitFile(file: unknown): string;
  /** Resolve an emitted file's final output name (Rollup `this.getFileName` 호환, #1880 PR6).
   * `this.emitFile` 이 돌려준 reference id → 최종 출력 파일명. asset hash 는 source 기반이라 emit
   * 시점에 확정되므로 같은(또는 먼저 완료된) hook 에서 즉시 조회 가능. 미등록 id 는 throw. */
  getFileName(referenceId: string): string;
  /** 모듈 그래프 정보(+plugin meta) 조회 (Rollup `this.getModuleInfo` 호환).
   * async build() 의 transform hook 에서만 사용 가능 (#1880 PR3). 그 외 hook/buildSync 에선 throw. */
  getModuleInfo(id: string): ManualChunksModuleInfo | null;
}

type ResolveIdResult = string | null | undefined | void | { id: string; external?: boolean };
type LoadResult = string | null | undefined | void | { code: string; map?: unknown };
type TransformResult = string | null | undefined | void | { code: string; map?: unknown };
type RenderChunkResult = string | null | undefined | void | { code: string };

export interface RollupPlugin {
  name: string;
  /** Rollup `resolveId`. Both a function and a vite 4+ new-style hook object `{ filter, handler }` are allowed. */
  resolveId?: Hook<
    (
      this: RollupPluginContext,
      source: string,
      importer?: string | null,
    ) => MaybePromise<ResolveIdResult>
  >;
  load?: Hook<(this: RollupPluginContext, id: string) => MaybePromise<LoadResult>>;
  transform?: Hook<
    (this: RollupPluginContext, code: string, id: string) => MaybePromise<TransformResult>
  >;
  renderChunk?: Hook<
    (this: RollupPluginContext, code: string, chunk: string) => MaybePromise<RenderChunkResult>
  >;
  generateBundle?: Hook<(this: RollupPluginContext, outputs: OutputFile[]) => MaybePromise<void>>;
  /** Once at bundle start. esbuild `onStart` / Rollup `buildStart`-compatible
   *  (#2156). ZNTC calls it with no arguments (esbuild style) — if a Rollup
   *  plugin expects the `options` argument, capture it in the plugin's own
   *  closure. */
  buildStart?: Hook<(this: RollupPluginContext) => MaybePromise<void>>;
  /** Once at bundle end. Rollup `buildEnd`-compatible — if there is an error, the build fails. */
  buildEnd?: Hook<(this: RollupPluginContext, error?: Error) => MaybePromise<void>>;
  /** After output files are written. Rollup `closeBundle`-compatible. */
  closeBundle?: Hook<(this: RollupPluginContext) => MaybePromise<void>>;
}

/** ZNTC native source-map parser 가 요구하는 V3 필드(version=3, sources array, mappings string)
 *  를 사전 검증한 후 `serializePluginSourceMap` 에 위임해 정규화. 일부 plugin (vue/svelte 등) 이
 *  `null` mappings · sources 누락된 sparse map 또는 `"3"` string version 을 반환할 수 있어
 *  V3 명세에 너그럽게 coerce 한다. 검증 실패 시 map 을 drop 하고 `onDrop` 으로 1회 알린다
 *  (조용히 drop 하면 plugin 작성자가 sourcemap 누락 원인을 추적 불가). */
function normalizeVitePluginSourceMap(
  map: unknown,
  onDrop: (reason: string) => void,
): string | undefined {
  if (map == null) return undefined;
  if (typeof map === 'object') {
    const obj = map as Record<string, unknown>;
    const ver = typeof obj.version === 'string' ? Number(obj.version) : obj.version;
    if (ver !== 3) {
      onDrop(`version=${String(obj.version)} (expected 3)`);
      return undefined;
    }
    if (!Array.isArray(obj.sources)) {
      onDrop(`missing sources array`);
      return undefined;
    }
    if (typeof obj.mappings !== 'string') {
      onDrop(`missing mappings string`);
      return undefined;
    }
  }
  try {
    return serializePluginSourceMap(map) ?? undefined;
  } catch (err) {
    onDrop(err instanceof Error ? err.message : String(err));
    return undefined;
  }
}

/**
 * @param onWarn `this.warn(...)` 을 받을 sink. native plugin dispatcher 는 이를 전달해
 *   경고를 `result.warnings` 로 surfacing 한다. 미전달 시(예: vitePlugin 어댑터) console.warn fallback.
 */
function createRollupPluginContext(
  pluginName: string,
  onWarn?: (diagnostic: Diagnostic) => void,
): RollupPluginContext {
  const ctx: RollupPluginContext = {
    error(error: unknown): never {
      throw error;
    },
    warn(message: unknown): void {
      const text = `@zntc/core [${pluginName}]: ${typeof message === 'string' ? message : String(message)}`;
      if (onWarn) onWarn({ text });
      else console.warn(text);
    },
    addWatchFile(_id: string): void {
      // no-op: ZNTC 는 plugin 이 알려준 추가 watch 파일을 native watcher 에 전파하는 surface 가
      // 아직 없다. 대부분 transform 의 부수 dep 추적용이라 source change 자체로 잡힌다.
      // SFC 의 `<style src="./x.css">` 같은 *외부* 파일 변경은 stale 캐시 가능 — 회귀 시 별도
      // surface 필요.
    },
    resolve(source, importer, _options): Promise<{ id: string; external?: boolean } | null> {
      // native resolver(순수 path resolution) 가 hook 별로 resolve 슬롯에 주입됨 (#1880 PR4).
      // sync native fn 을 Promise 로 감싸 Rollup async 시그니처에 맞춘다. skipSelf 는 native-only
      // scope 에서 자명 충족(native resolver 는 plugin resolveId 를 타지 않음).
      const fn = nativePorts(ctx)?.resolve;
      if (typeof fn !== 'function') {
        throw new Error(
          `@zntc/core [${pluginName}]: this.resolve() 는 async build() 의 resolveId/load/transform hook 에서만 사용 가능합니다 (#1880 PR4).`,
        );
      }
      return Promise.resolve(fn(source, importer));
    },
    emitFile(file: unknown): string {
      // native 가 hook 별로 emitFile 슬롯에 주입 (#1880 PR5/6). type:'asset' 만 — 명시 fileName
      // 또는 name(source hash 파일명 자동 생성) 중 하나 필요. 검증은 여기서, native 는 store append.
      const fn = nativePorts(ctx, true)?.emitFile;
      if (typeof fn !== 'function') {
        throw new Error(
          `@zntc/core [${pluginName}]: this.emitFile() 는 async build() 의 resolveId/load/transform hook 에서만 사용 가능합니다 (#1880 PR5).`,
        );
      }
      if (typeof file !== 'object' || file === null) {
        throw new Error(`@zntc/core [${pluginName}]: this.emitFile() 는 객체 인자가 필요합니다.`);
      }
      const f = file as {
        type?: unknown;
        fileName?: unknown;
        name?: unknown;
        source?: unknown;
        id?: unknown;
        implicitlyLoadedAfterOneOf?: unknown;
      };
      // type:'chunk' (#1880 PR7-2b/2c): id(graph 모듈/신규)를 별도 chunk 로 분리. name 은 [name]
      // 패턴, fileName 은 명시 출력명. this.getFileName(refId) 로 최종 파일명 조회(PR7-2c).
      if (f.type === 'chunk') {
        if (typeof f.id !== 'string' || f.id.length === 0) {
          throw new Error(
            `@zntc/core [${pluginName}]: this.emitFile({ type: 'chunk' }) 는 비어있지 않은 id(모듈 specifier)가 필요합니다 (#1880 PR7-2b).`,
          );
        }
        // #3664: implicitlyLoadedAfterOneOf — 지정 시 string[] 이어야 한다. 잘못된 값을 silent-drop
        // 하면 사용자가 선언한 load-order 관계가 조용히 사라지므로 id 와 동일하게 throw 로 surfacing.
        if (
          f.implicitlyLoadedAfterOneOf !== undefined &&
          (!Array.isArray(f.implicitlyLoadedAfterOneOf) ||
            !f.implicitlyLoadedAfterOneOf.every((x) => typeof x === 'string'))
        ) {
          throw new Error(
            `@zntc/core [${pluginName}]: this.emitFile({ type: 'chunk' }) 의 implicitlyLoadedAfterOneOf 는 문자열 id 배열이어야 합니다 (#3664).`,
          );
        }
        const chunkRef = fn({
          chunkId: f.id,
          chunkName: typeof f.name === 'string' && f.name.length > 0 ? f.name : undefined,
          // 명시 fileName 은 "정확히 그대로(hash/[name] 패턴 우회)" 출력 — Rollup emitFile chunk fileName.
          // 미지정이면 name 기반 [name]-[hash]. getFileName(refId) 가 둘 다 최종명 반환 (#1880 PR7-2c/2d).
          chunkFileName:
            typeof f.fileName === 'string' && f.fileName.length > 0 ? f.fileName : undefined,
          // #3664: implicitlyLoadedAfterOneOf — 이 chunk 가 로드되기 전 먼저 로드되는 모듈 id 들.
          // getModuleInfo(manualChunks meta)로 양방향 관계 조회 가능. (청크 중복제거 최적화는 follow-up)
          // 위에서 검증됨 → 여기선 undefined 이거나 유효한 string[]. 빈 배열은 undefined 로.
          chunkImplicitlyLoadedAfterOneOf:
            Array.isArray(f.implicitlyLoadedAfterOneOf) && f.implicitlyLoadedAfterOneOf.length > 0
              ? (f.implicitlyLoadedAfterOneOf as string[])
              : undefined,
        });
        if (typeof chunkRef !== 'string') {
          throw new Error(
            `@zntc/core [${pluginName}]: this.emitFile({ type: 'chunk', id: ${JSON.stringify(f.id)} }) 가 reference id 를 반환하지 못했습니다.`,
          );
        }
        return chunkRef;
      }
      if (f.type !== 'asset') {
        throw new Error(
          `@zntc/core [${pluginName}]: this.emitFile({ type: '${String(f.type)}' }) 는 아직 미지원입니다 — 현재 type:'asset'/'chunk' 만 지원 (#1880 PR7-2b).`,
        );
      }
      // 빈 문자열은 native getStringArg 가 missing(silent null)으로 취급하므로 비어있지 않은 값만 허용.
      const hasFileName = typeof f.fileName === 'string' && f.fileName.length > 0;
      const hasName = typeof f.name === 'string' && (f.name as string).length > 0;
      if (!hasFileName && !hasName) {
        throw new Error(
          `@zntc/core [${pluginName}]: this.emitFile() asset 은 비어있지 않은 fileName 또는 name 이 필요합니다 (#1880 PR6).`,
        );
      }
      if (typeof f.source !== 'string' && !(f.source instanceof Uint8Array)) {
        throw new Error(
          `@zntc/core [${pluginName}]: this.emitFile() asset 은 source(string | Uint8Array) 가 필요합니다.`,
        );
      }
      // fileName 우선, 없으면 name 으로 hash 파일명 자동 생성(native emitAssetByName).
      const referenceId = hasFileName
        ? fn({ fileName: f.fileName as string, source: f.source })
        : fn({ name: f.name as string, source: f.source });
      // native 는 OOM/내부 실패 시 null 을 반환 — Rollup 의 `=> string` 계약을 지키도록 throw
      // (silent null 이 reference id 자리에 새어 나가 downstream 에서 모호한 에러를 내는 것 방지).
      if (typeof referenceId !== 'string') {
        throw new Error(
          `@zntc/core [${pluginName}]: this.emitFile(${JSON.stringify(hasFileName ? f.fileName : f.name)}) 가 reference id 를 반환하지 못했습니다 (asset emit 실패).`,
        );
      }
      return referenceId;
    },
    getFileName(referenceId: string): string {
      // native 가 hook 별로 getFileName 슬롯에 주입 (#1880 PR6/2c). reference id → 최종 출력 파일명.
      // asset 은 resolveId/load/transform 에서 즉시; chunk 는 청킹 후라 generateBundle 에서 확정.
      const fn = nativePorts(ctx, true)?.getFileName;
      if (typeof fn !== 'function') {
        throw new Error(
          `@zntc/core [${pluginName}]: this.getFileName() 는 resolveId/load/transform/generateBundle hook 에서만 사용 가능합니다 (#1880 PR6/2c).`,
        );
      }
      const name = fn(referenceId);
      if (typeof name !== 'string') {
        throw new Error(
          `@zntc/core [${pluginName}]: this.getFileName(${JSON.stringify(referenceId)}) — 알 수 없는 reference id (미emit, 또는 chunk 를 청킹 전 hook 에서 조회 — chunk 파일명은 generateBundle 에서 확정).`,
        );
      }
      return name;
    },
    getModuleInfo(id: string): ManualChunksModuleInfo | null {
      // native 가 transform hook 에 한해 graph-bound fn 을 getModuleInfo 슬롯에 주입 (#1880 PR3).
      const fn = nativePorts(ctx)?.getModuleInfo;
      if (typeof fn !== 'function') {
        throw new Error(
          `@zntc/core [${pluginName}]: this.getModuleInfo() 는 async build() 의 transform hook 에서만 사용 가능합니다 (#1880 PR3).`,
        );
      }
      return fn(id);
    },
  };
  return ctx;
}

/** 동일 plugin 의 동일 sourcemap drop reason 은 한 번만 warn — vue/svelte SFC 처럼 모듈 N 개에서
 *  같은 메시지가 반복되면 콘솔이 노이즈로 가득 차 원인을 가린다. */
function createDropWarner(context: RollupPluginContext): (reason: string) => void {
  const seen = new Set<string>();
  return (reason) => {
    if (seen.has(reason)) return;
    seen.add(reason);
    context.warn(`sourcemap dropped: ${reason}`);
  };
}

// The Rollup adapter has its own stable context. It may borrow only the
// current emit functions, including across an awaited callback.
function forwardEmitContext(nativeThis: unknown, viteCtx: RollupPluginContext): void {
  const scope = hookScope.getStore();
  if (scope && scope.context === nativeThis) scope.viteContext = viteCtx;
}

export function vitePlugin(rollupPlugin: RollupPlugin): ZntcPlugin {
  return {
    name: rollupPlugin.name,
    setup(build) {
      const context = createRollupPluginContext(rollupPlugin.name);
      const onDropSourceMap = createDropWarner(context);
      const resolveId = extractHandler(rollupPlugin.resolveId);
      if (resolveId) {
        build.onResolve({ filter: /.*/ }, function (this: RollupPluginContext, args) {
          forwardEmitContext(this, context);
          const importer = args.importer && moduleId({ ...args, path: args.importer });
          const result = resolveId.call(context, args.path, importer);
          return mapMaybePromise(result, (result) => {
            if (result == null) return null;
            if (typeof result === 'string') return { path: result };
            if (typeof result === 'object' && 'id' in result) {
              return { path: result.id, external: result.external };
            }
            return null;
          });
        });
      }

      const load = extractHandler(rollupPlugin.load);
      if (load) {
        build.onLoad({ filter: /.*/ }, function (this: RollupPluginContext, args) {
          forwardEmitContext(this, context);
          const result = load.call(context, moduleId(args));
          return mapMaybePromise(result, (result) => {
            if (result == null) return null;
            if (typeof result === 'string') return { contents: result };
            if (typeof result === 'object' && 'code' in result) {
              return {
                contents: result.code,
                map: normalizeVitePluginSourceMap(result.map, onDropSourceMap),
              };
            }
            return null;
          });
        });
      }

      const transform = extractHandler(rollupPlugin.transform);
      if (transform) {
        build.onTransform({ filter: /.*/ }, function (this: RollupPluginContext, args) {
          forwardEmitContext(this, context);
          const result = transform.call(context, args.code, moduleId(args));
          return mapMaybePromise(result, (result) => {
            if (result == null) return null;
            if (typeof result === 'string') return { code: result };
            if (typeof result === 'object' && 'code' in result) {
              return {
                code: result.code,
                map: normalizeVitePluginSourceMap(result.map, onDropSourceMap),
              };
            }
            return null;
          });
        });
      }

      const renderChunk = extractHandler(rollupPlugin.renderChunk);
      if (renderChunk) {
        build.onRenderChunk({ filter: /.*/ }, function (this: RollupPluginContext, args) {
          // emit 미지원 hook — forward 로 어댑터 context 의 stale 슬롯을 clear(native this 슬롯 없음)
          // 해야 transform 등에서 남은 슬롯으로 emitFile 이 잘못 동작하는 것을 막는다(#1880 PR7).
          forwardEmitContext(this, context);
          const result = renderChunk.call(context, args.code, args.chunk);
          return mapMaybePromise(result, (result) => {
            if (result == null) return null;
            if (typeof result === 'string') return { code: result };
            if (typeof result === 'object' && 'code' in result) {
              return { code: result.code };
            }
            return null;
          });
        });
      }

      const generateBundle = extractHandler(rollupPlugin.generateBundle);
      if (generateBundle) {
        build.onGenerateBundle(function (this: RollupPluginContext, outputs) {
          forwardEmitContext(this, context); // stale 슬롯 clear (위 동일)
          return generateBundle.call(context, outputs);
        });
      }

      const buildStart = extractHandler(rollupPlugin.buildStart);
      if (buildStart) {
        build.onBuildStart(function (this: RollupPluginContext) {
          forwardEmitContext(this, context);
          return buildStart.call(context);
        });
      }

      const buildEnd = extractHandler(rollupPlugin.buildEnd);
      if (buildEnd) {
        build.onBuildEnd(function (this: RollupPluginContext, err) {
          forwardEmitContext(this, context);
          return buildEnd.call(context, err);
        });
      }

      const closeBundle = extractHandler(rollupPlugin.closeBundle);
      if (closeBundle) {
        build.onCloseBundle(function (this: RollupPluginContext) {
          forwardEmitContext(this, context);
          return closeBundle.call(context);
        });
      }
    },
  };
}

/**
 * Bundles in watch mode. On file changes: incremental rebuild + HMR diff.
 * Calls the onReady callback when the initial build completes, and onRebuild
 * on each rebuild.
 *
 * Plugin lifecycle call order: buildStart → (NAPI build/rebuild) → buildEnd
 * → onReady/onRebuild → closeBundle. closeBundle is called even if there is no
 * callback or it throws.
 */
export function watch(options: BuildOptions): WatchHandle {
  const n = diskNative();

  const { napiOptions: nativeOpts, cleanup } = prepareNapiOptions(options);
  // #3795 — `prepareNapiOptions` 가 `outdir` 를 delete 함 (build/buildSync 케이스는 JS-side
  // writeOutputFiles 가 outdir 처리). 그러나 watch worker thread 는 NAPI 안에서 직접
  // `o.path` (bundler 가 outdir-relative 로 생성) 로 createFile/writeAll 수행하므로 outdir
  // 정보가 필요. 사용자가 명시한 outdir 를 watch path 에 한해 다시 주입.
  if (options.outdir !== undefined) nativeOpts.outdir = options.outdir;
  const dispatcher = resolveDispatcher(options);

  const cli = typeof nativeOpts._cliResult === 'function' ? nativeOpts._cliResult : undefined;
  if (cli) {
    // The CLI must acknowledge writes synchronously, before the next scan.
    // Public watch callbacks continue to receive the compact HMR events.
    nativeOpts._cliResult = true;
    const publish = (result: BuildResult) => {
      try {
        if (result?.outputFiles) {
          wrapOutputFiles(result);
          if (dispatcher) collectPluginDiagnostics(result, dispatcher);
          postProcessCssOutputs(result, options);
        }
        return cli(result);
      } finally {
        dispatchCloseBundle();
      }
    };
    nativeOpts.onReady = nativeOpts.onRebuild = publish;
  } else {
    delete nativeOpts._cliResult;
  }
  function dispatchCloseBundle() {
    if (!dispatcher) return;
    void dispatcher('closeBundle', undefined, null)
      .catch(() => {})
      .finally(() => {
        for (const w of dispatcher.takePluginWarnings()) console.warn(w.text);
      });
  }
  if (dispatcher) nativeOpts._pluginDispatcher = dispatcher;
  if (dispatcher && !cli) {
    // native 측은 onReady/onRebuild 결과 promise 를 await 하지 않으므로 모든 rejection 을
    // swallow — 그렇지 않으면 user callback throw 와 closeBundle dispatch 실패가
    // unhandledRejection 으로 샌다. build() 는 await 가능해 이 래핑이 필요 없다.
    const wrapWatchCallback =
      <T>(callback?: (event: T) => void | Promise<void>) =>
      (event: T) => {
        void Promise.resolve()
          .then(() => callback?.(event))
          .finally(dispatchCloseBundle)
          .catch(() => {});
      };

    nativeOpts.onReady = wrapWatchCallback(options.onReady);
    nativeOpts.onRebuild = wrapWatchCallback(options.onRebuild);
  }

  let handle: WatchHandle;
  try {
    handle = n.watch(nativeOpts);
  } catch (err) {
    cleanup();
    throw err;
  }
  return {
    stop() {
      try {
        handle.stop();
      } finally {
        cleanup();
      }
    },
    getBundleSourceMap() {
      return handle.getBundleSourceMap();
    },
    getHmrSourceMap(moduleId: string) {
      return handle.getHmrSourceMap(moduleId);
    },
    requestLazySeed(path: string) {
      handle.requestLazySeed(path);
    },
  };
}
