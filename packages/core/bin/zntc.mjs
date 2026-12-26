#!/usr/bin/env node

/**
 * ZNTC CLI — Node.js/Bun 호환 CLI
 *
 * 내부적으로 @zntc/core NAPI 바인딩을 사용하여 트랜스파일/번들링을 수행.
 * Watch/Serve는 JS 레이어에서 구현.
 */

import { existsSync, readdirSync, readFileSync, realpathSync, statSync, unlinkSync } from 'node:fs';
import { resolve, dirname, basename, extname, join, sep, relative, isAbsolute } from 'node:path';
import { createServer, get } from 'node:http';
import { createServer as createHttpsServer, get as getHttps } from 'node:https';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';

import {
  applyFlagAction,
  KNOWN_FLAGS,
  matchFlagFromRegistry,
  normalizeFallback,
  SERVER,
  unusedFlags,
} from './cli-flags.mjs';
import { cleanAssetCatalog, planRnAssets, withoutRegisteredAssets } from './rn-asset-copy.mjs';
import {
  buildRnBundleExtra,
  buildRnBundleOverride,
  buildRnDevServerInput,
} from './rn-dev-input.mjs';
import { applyColorPreference, printZntcBanner } from './banner.mjs';
import {
  corsHeaders,
  decodePath,
  isSharedFile,
  PRIVATE_FILE,
  refuseRequest,
  restAfter,
} from './serve-access.mjs';

function isMissingBuiltCore(error) {
  if (!error || error.code !== 'ERR_MODULE_NOT_FOUND') return false;
  const builtCorePath = fileURLToPath(new URL('../dist/index.js', import.meta.url));
  return String(error.message ?? '').includes(builtCorePath);
}

async function loadCoreModule() {
  try {
    return await import('../dist/index.js');
  } catch (error) {
    if (!isMissingBuiltCore(error)) throw error;
    console.error('error: @zntc/core JS bundle is missing');
    console.error('');
    console.error('note: zntc CLI runs the built JS entry at packages/core/dist/index.js.');
    console.error('note: source TypeScript is not loaded directly by Node.');
    console.error('');
    console.error('help: run `bun run --cwd packages/core build:js` from the repository root.');
    console.error(
      'help: for a full local build (NAPI binary 포함), run `bun run --cwd packages/core build:local`.',
    );
    process.exit(1);
  }
}

const coreModule = await loadCoreModule();
const {
  init,
  transpile,
  build,
  buildAppSync,
  DEVELOPMENT_OPTIONS,
  eventErrors,
  formatError,
  formatErrors,
  stackPlaces,
  buildInputs,
  buildSync,
  watch,
  isPrivatePath,
  envToDefine,
  filterWorkspaces,
  findConfigPath,
  findModeConfigPath,
  findWorkspacePath,
  identifyWorkspaceEntries,
  importAndResolveDefault,
  KNOWN_CONFIG_KEYS,
  loadConfig,
  loadEnvForCli,
  loadIdentifiedConfig,
  loadWorkspace,
  mergeUserConfigs,
  moduleInputs,
  normalizeAppBase,
  suggestKey,
  tokenize,
  configureProfile,
  profileReport,
  configForPage,
  refusedPageOptions,
  validateTsConfigRaw,
  warnUnknownKeys,
  writeOutputArtifacts,
} = coreModule;

export { KNOWN_FLAGS };
const requireFromCli = createRequire(import.meta.url);
const cliNodeModules = resolve(dirname(fileURLToPath(import.meta.url)), '../../..', 'node_modules');

// `@zntc/core` 패키지 version — dev server banner 의 v0.x.y 자리에 표시.
// dev / serve / RN dev 분기에서만 사용되므로 lazy 로 읽어 `zntc <file>` 같은
// one-shot CLI 의 cold start 비용 회피.
let cliVersionCache;
function getCliVersion() {
  if (cliVersionCache !== undefined) return cliVersionCache;
  try {
    cliVersionCache = requireFromCli('../package.json').version;
  } catch {
    cliVersionCache = null;
  }
  return cliVersionCache;
}

// ─── CLI 인자 파싱 ───

function usageLines(command) {
  if (command === 'dev') {
    return [
      'Usage: zntc dev [root] [options]',
      '',
      'Options:',
      '  --host [host]              Host to listen on (default: localhost)',
      '  --port <port>              Port to listen on (default: 12300)',
      '  --allowed-hosts=<hosts>    More host names to answer to, for tunnels (a.example,.b.example)',
      '  --open                     Open the app URL in the browser',
      '  --lazy                     Compile dynamic import() chunks on demand',
      '  --mode <mode>              Load mode-specific config and .env files',
      '  --base <path>              Base public path',
      '  --entry-html <path>        HTML entry file',
      '  --public-dir <path|false>  Public directory to serve',
      '  --help, -h                 Show this help message',
    ];
  }
  if (command === 'build') {
    return [
      'Usage: zntc build [root] [options]',
      '',
      'Options:',
      '  --outdir <dir>             Output directory',
      '  --mode <mode>              Load mode-specific config and .env files',
      '  --base <path>              Base public path',
      '  --entry-html <path>        HTML entry file',
      '  --public-dir <path|false>  Public directory to copy',
      '  --minify                   Minify output',
      '  --sourcemap[=mode]         Emit source maps',
      '  --help, -h                 Show this help message',
    ];
  }
  if (command === 'bundle') {
    return [
      'Usage: zntc bundle <entry.ts> [options]',
      '',
      'Bundles the entry and everything it imports. Same as `zntc --bundle <entry.ts>`.',
      'Without an output path the bundle goes to stdout.',
      '',
      'Options:',
      '  --outfile <file>, -o <file> Output file',
      '  --outdir <dir>             Output directory',
      '  --platform=<name>          browser, node, neutral or react-native',
      '  --hermes-bytecode          Write Hermes bytecode (react-native only)',
      '  --format=<name>            esm, cjs, iife, umd or amd (default: by the extension of the',
      '                             output, .mjs is esm and .cjs is cjs, otherwise esm; iife for a',
      '                             React Native bundle in one file)',
      '  --splitting                Split shared and dynamic imports into chunks',
      '  --minify                   Minify output',
      '  --sourcemap[=mode]         Emit source maps',
      '  --watch, -w                Rebuild on changes',
      '  --help, -h                 Show this help message',
      '',
      'Run `zntc --help` for the other options.',
    ];
  }
  if (command === 'preview') {
    return [
      'Usage: zntc preview [outdir] [options]',
      '',
      'Options:',
      '  --host [host]              Host to listen on (default: localhost)',
      '  --port <port>              Port to listen on (default: 12300)',
      '  --strict-port              Exit if the specified port is already in use',
      '  --allowed-hosts=<hosts>    More host names to answer to, for tunnels (a.example,.b.example)',
      '  --open                     Open the preview URL in the browser',
      '  --base <path>              Base public path',
      '  --spa-fallback[=path]      Serve an HTML fallback for app routes',
      '  --certfile <path>          HTTPS certificate file',
      '  --keyfile <path>           HTTPS key file',
      '  --help, -h                 Show this help message',
    ];
  }
  if (command === 'verify') {
    return [
      'Usage: zntc verify <path-or-url> [options]',
      '',
      'Loads the target in a headless Chromium and reports pageerror,',
      'console.error, 4xx responses, and request failures. Exits non-zero',
      'on any captured event so CI can gate on real browser runtime errors.',
      '',
      'Options:',
      '  --verify-timeout <ms>          Page load timeout (default: 10000)',
      '  --verify-ignore <pattern>      Regex to skip matching console/url events (repeatable)',
      '  --verify-allow-console-error   console.error events do not affect exit code',
      '  --verify-json                  Emit machine-readable report on stdout',
      '  --verify-report <path>         Write JSON report to file',
      '  --help, -h                     Show this help message',
      '',
      'Requires Playwright (peer/optional):',
      '  npm install --save-dev playwright',
      '  npx playwright install chromium',
    ];
  }
  return [
    'Usage: zntc [options] <file.ts>',
    '       zntc bundle <entry.ts> -o out.js',
    '       zntc --serve --bundle <entry.ts>',
    '       zntc dev [root]',
    '       zntc build [root]',
    '       zntc preview [outdir]',
    '',
    'Options:',
    '  --bundle                   Bundle dependencies',
    '  --packages=external        Treat all bare package imports as external',
    '  --pure:CALLEE              Mark matching call/new expressions as removable when unused',
    '  --line-limit=<n>           Wrap generated output lines after safe token boundaries',
    '  --conditions=<csv>         Add custom package exports conditions',
    '  --node-paths=<csv>         Add bare specifier lookup directories',
    '  --global:SPEC=NAME         Map external specifier to IIFE/UMD global',
    '  --intro=<text>             Insert wrapper-internal text before bundle code',
    '  --outro=<text>             Insert wrapper-internal text after bundle code',
    '  --tree-shaking[=false]     Tree shaking (default: true; --no-tree-shaking to disable)',
    '  --scope-hoist[=false]      Scope hoisting (default: true; --no-scope-hoist to disable)',
    '  --emit-disk-sourcemap[=false] Write .map to disk in watch mode (default: true)',
    '  --fallback:SPEC=TARGET     Fallback resolution on failure (=false → empty module)',
    '  --block-list=<pattern>     Block module resolution by pattern (repeatable)',
    '  --min-chunk-size=<n>       Merge small common chunks below n bytes',
    '  --ignore-annotations       Ignore pure/sideEffects annotations',
    '  --jsx-side-effects         Preserve unused JSX expressions',
    '  --profile=<csv>            Collect profile categories (all, parse, transform, ...)',
    '  --profile-level=<level>    Profile level: summary, detailed, per-module, per-pass',
    '  --profile-format=<format>  Profile output: table, tree, json, csv',
    '  --runtime-polyfills=<mode> Inject core-js runtime polyfills: auto, usage, entry, off',
    "  --runtime-target=<query>   Runtime polyfill Browserslist target (repeatable: 'chrome >= 87', 'safari >= 14')",
    '  --core-js=<version>        core-js version used for runtime polyfill compatibility',
    '  --stop-after=<phase>       Stop transpile after a given phase (debug)',
    '  --tokenize[=false]         Print scanner tokens instead of generated code',
    '  --tokenize-format=<format> Token output: text or json',
    '  --outdir <dir>             Output directory',
    '  --outfile <file>, -o <file> Output file',
    '  --allow-overwrite          Permit output paths to overwrite input files',
    '  --watch, -w                Rebuild on changes',
    '  --serve [dir]              Serve bundled output',
    '  --config <path>            Config file path',
    '  --no-config                Skip config file discovery/loading (CLI flags only)',
    '  --color, --no-color        Force or disable colored output (honors NO_COLOR)',
    '  --version, -v              Print version and exit',
    '  --test262 <dir>            Run Zig Test262 runner via zig build test262-run',
    '  --help, -h                 Show this help message',
  ];
}

function printUsage(command, stream = console.log) {
  stream(usageLines(command).join('\n'));
}

// Consume the restart marker before loading user code. Keep the original
// argument vector intact, including values which happen to look like flags.
const restartMode = process.env.__ZNTC_WATCH_RESTART;
delete process.env.__ZNTC_WATCH_RESTART;
const supervised = !!process.send && restartMode === 'child';
const resumedWatch = restartMode === 'exec' || supervised;
if (supervised) process.once('disconnect', () => process.exit(0));

function parseArgs(argv) {
  const args = argv.slice(2);
  const appCommands = new Set(['dev', 'build', 'preview', 'verify']);
  const appCommand = appCommands.has(args[0]) ? args.shift() : undefined;
  // `zntc bundle <entry>` is `zntc --bundle <entry>`. A directory of that name is `./bundle`.
  const bundleCommand = !appCommand && args[0] === 'bundle' ? args.shift() : undefined;
  const opts = {
    appCommand,
    usageCommand: appCommand ?? bundleCommand,
    _usedFlags: [],
    help: false,
    version: false,
    // config 자동 탐색·로드 우회 (--no-config). --config 명시보다 우선.
    // workspace 모드(--workspace)는 config 가 본질이라 미적용 (경고만).
    noConfig: false,
    // 색상 출력 강제(true)/억제(false). undefined = NO_COLOR/FORCE_COLOR + TTY 자동.
    color: undefined,
    parseError: false,
    appRoot: undefined,
    previewDir: undefined,
    entryPoints: [],
    // SCALAR_KEYS (mergeConfigIntoOpts) 의 다른 키들과 동일하게 `undefined` 기본값 사용.
    // 과거 `null` 이었으나 머지 조건이 `=== undefined` 라 `zntc.config.json` 의 outdir/outfile
    // 만 silent drop 되는 회귀가 있었음. 모든 사용처가 truthy 검사 (`if (opts.outdir)`) 라
    // null → undefined 변경은 동작 영향 없음.
    outfile: undefined,
    outdir: undefined,
    bundle: false,
    watch: false,
    watchJson: false,
    // SCALAR_KEYS 머지 키 — config.watchDelay 가 적용되려면 default 가 `undefined`
    // 여야 한다(머지 조건 `opts[key] === undefined`). 16ms 디바운스 default 는
    // 소비처(setTimeout)에서 `?? 16` 으로 보정(#4223 — 이전 `16` default 라 config
    // watchDelay 가 silent 무시되던 schema-drift 가드 발동).
    watchDelay: undefined,
    serve: false,
    serveDir: '.',
    port: undefined,
    host: undefined,
    allowedHosts: [],
    strictPort: false,
    open: false,
    proxy: {},
    format: undefined,
    platform: undefined,
    minify: false,
    minifyWhitespace: false,
    minifyIdentifiers: false,
    minifySyntax: false,
    sourcemap: false,
    // undefined: NAPI 측이 missing 시 "linked" fallback. CLI/config 명시 시 override.
    sourcemapMode: undefined,
    // undefined: NAPI 측이 missing 시 "auto" fallback (#2159).
    outputExports: undefined,
    sourcemapDebugIds: false,
    sourcesContent: true,
    splitting: undefined,
    metafile: undefined,
    analyze: false,
    treeShaking: true,
    // 엔진 기본값 true — `--no-*` / `--*=false` 또는 config false 로만 끈다.
    scopeHoist: true,
    moduleSpecifierMap: undefined,
    emitDiskSourcemap: true,
    fallback: {},
    blockList: [],
    external: [],
    packagesExternal: false,
    define: {},
    alias: {},
    externalAlias: {},
    banner: undefined,
    footer: undefined,
    globalName: undefined,
    publicPath: undefined,
    entryNames: undefined,
    chunkNames: undefined,
    assetNames: undefined,
    // #4466 — undefined 여야 native default(4096)를 덮지 않는다. 명시 0 = 인라인 끔.
    assetInlineLimit: undefined,
    cssNames: undefined,
    jsx: undefined,
    jsxDev: false,
    jsxFactory: undefined,
    jsxFragment: undefined,
    jsxImportSource: undefined,
    // undefined 기본값이어야 RN dev server 의 자체 default(true)를 막지 않는다.
    // `--dev` / config.devMode=true 만 명시 opt-in 으로 BuildOptions devMode에 전달.
    devMode: undefined,
    flow: false,
    // Left undefined until someone sets them, so that a tsconfig can.
    experimentalDecorators: undefined,
    emitDecoratorMetadata: undefined,
    useDefineForClassFields: undefined,
    keepNames: false,
    shimMissingExports: false,
    preserveSymlinks: false,
    resolveSymlinkSiblings: false,
    // canonical shape — BOOL_KEYS 머지 키. 이전 opts default 누락으로
    // config.disableHierarchicalLookup 가 silent 무시되던 pre-existing 버그
    // (깨진 double-quote 가드가 은폐, C4 fix 로 검출).
    disableHierarchicalLookup: false,
    charsetUtf8: false,
    asciiOnly: false,
    quotes: undefined,
    inject: [],
    pure: [],
    plugins: [],
    pluginPaths: [],
    stdin: false,
    project: undefined,
    tsconfigRaw: undefined,
    logLevel: undefined,
    jobs: undefined,
    logLimit: undefined,
    lineLimit: undefined,
    minChunkSize: undefined,
    clean: false,
    allowOverwrite: false,
    preserveModules: false,
    preserveModulesRoot: undefined,
    inlineDynamicImports: undefined,
    loader: {},
    legalComments: undefined,
    resolveExtensions: [],
    mainFields: [],
    rnPlatform: undefined,
    rnVersion: undefined,
    diskCache: false, // #4438 디스크 캐시 활성 (--disk-cache)
    cacheDir: undefined, // #4438 디스크 캐시 경로 (--cache-dir)
    jsxInJs: false,
    outExtension: undefined,
    sourceRoot: undefined,
    target: undefined,
    verbatimModuleSyntax: undefined,
    browserslist: undefined,
    outbase: undefined,
    drop: [],
    dropLabels: [],
    certfile: undefined,
    keyfile: undefined,
    configPath: undefined, // --config <path> 명시 시 자동 탐색 우회
    mode: undefined, // --mode <name> 함수형 config / mode 별 config 머지 (#2110) 에서 사용
    envPrefixes: undefined, // --env-prefix=VITE_,ZNTC_ — undefined 면 loadEnv default 사용
    envDir: undefined, // --env-dir <path> — undefined 면 cwd
    workspaceConfig: undefined, // --workspace-config <path> — 명시 시 자동 탐색 우회 (#2111)
    workspace: undefined, // --workspace <name> — 단일 entry 만 빌드 (#2111)
    entryHtml: undefined,
    publicDir: undefined,
    base: undefined,
    spaFallback: undefined,
    intro: undefined,
    outro: undefined,
    globals: {},
    conditions: [],
    nodePaths: [],
    profile: [],
    // canonical opts shape — ARRAY_KEYS 머지 키는 default 에 존재해야
    // (drift-guard #2112). 미존재 시 lazy 초기화돼 머지 조건이 어긋남.
    globalIdentifiers: [],
    polyfills: [],
    runBeforeMain: [],
    watchFolders: [],
    watchInclude: [],
    watchExclude: [],
    profileLevel: undefined,
    profileFormat: undefined,
    runtimePolyfills: undefined,
    coreJs: undefined,
    runtimeTargetQueries: [],
    ignoreAnnotations: false,
    jsxSideEffects: false,
    stopAfter: undefined,
    tokenize: false,
    tokenizeFormat: 'text',
    test262: undefined,
    // verify 모드 (`zntc verify <path-or-url>`) 전용 — FLAG_REGISTRY 가 다른 모드에서
    // 매칭해도 핸들러가 무시. verifyTarget 만 positional 로 채워진다.
    verifyTarget: undefined,
    verifyJson: false,
    verifyReport: undefined,
    verifyTimeout: undefined,
    verifyIgnore: [],
    verifyAllowConsoleError: false,
  };

  if (appCommand === 'dev') {
    opts.serve = true;
    opts.bundle = true;
    opts.watch = true;
    // #3793 — `zntc dev` 는 incremental HMR 활성 (__zntc_apply_update / __esm register
    // 주입) 이 필수. 명시 안 set 시 initial bundle 이 production 모드로 빌드돼 HMR
    // 런타임 누락 → broadcast 된 Update 가 client 에서 fallback reload. user 가
    // 명시적으로 `--dev=false` 줘서 override 하기 전엔 dev 모드 default 보장.
    opts.devMode = true;
    // RFC_LAZY_DEV_MODULE_HMR PR-5 / web React Fast Refresh: dev 는 reactRefresh 기본 on.
    // 번들러는 React 컴포넌트가 있는 모듈에만 $RefreshReg$/accept 를 emit(비-React 무해).
    // 브라우저 런타임 preamble 주입은 runServe 가 react 존재 시에만 한다(비-React 노이즈 0).
    // 명시 flag(`--react-refresh=false`)는 아래 flag 파싱이 덮어쓴다.
    if (opts.reactRefresh === undefined) opts.reactRefresh = true;
  } else if (appCommand === 'build' || bundleCommand) {
    opts.bundle = true;
  } else if (appCommand === 'preview') {
    opts.serve = true;
  }

  for (let i = 0; i < args.length; i++) {
    const arg = args[i];

    // stdin
    if (arg === '-') {
      opts.stdin = true;
      continue;
    }

    // positional (파일 경로)
    if (!arg.startsWith('-')) {
      if (opts.appCommand === 'dev' || opts.appCommand === 'build') {
        if (opts.appRoot !== undefined) {
          console.error(`error: unexpected argument '${arg}', the page is in '${opts.appRoot}'`);
          opts.parseError = true;
        }
        opts.appRoot ??= arg;
      } else if (opts.appCommand === 'preview') {
        opts.previewDir = opts.previewDir ?? arg;
      } else if (opts.appCommand === 'verify') {
        opts.verifyTarget = opts.verifyTarget ?? arg;
      } else {
        opts.entryPoints.push(arg);
      }
      continue;
    }

    // registry-driven 매칭. 새 flag 는 FLAG_REGISTRY 에 entry 한 줄만 추가.
    const matched = matchFlagFromRegistry(arg, args, i);
    if (matched) {
      applyFlagAction(opts, matched.spec, matched.action);
      opts._usedFlags.push(matched.spec);
      i += matched.consumed - 1;
      continue;
    }

    // ─── 특수 형식 (registry 표현이 어색해 if-chain 잔존) ───

    // `--serve [DIR]` — 다음 토큰이 flag 아니면 serveDir 로 사용 (next-arg optional, default 유지)
    if (arg === '--serve') {
      opts.serve = true;
      opts._usedFlags.push({ flag: arg, only: SERVER });
      if (i + 1 < args.length && !args[i + 1].startsWith('-')) {
        opts.serveDir = args[++i];
      }
      continue;
    }

    // `--host [VALUE]` — pair-form 이지만 누락 시 default "0.0.0.0".
    // registry 의 string kind 와 의미 다름 (누락 시 undefined 가 아닌 명시 default).
    if (arg === '--host') {
      opts._usedFlags.push({ flag: arg, only: SERVER });
      opts.host = args[++i] || '0.0.0.0';
      continue;
    }

    // dev-server proxy — `--proxy /api=http://localhost:8080` 형식 (특수 parser)
    if (arg.startsWith('--proxy')) {
      opts._usedFlags.push({ flag: '--proxy', only: SERVER });
      const [path, target] =
        arg.split('=').length > 1
          ? [arg.split(' ')[0].replace('--proxy', '').replace('=', ''), args[i].split('=')[1]]
          : [args[++i]?.split('=')[0], args[i]?.split('=')[1]];
      if (path && target) opts.proxy[path] = target;
      continue;
    }

    // unknown — typo 시 가장 가까운 known flag 제안 (Levenshtein, threshold 2).
    if (opts.logLevel !== 'silent') {
      const suggestion = suggestKey(arg, KNOWN_FLAGS);
      console.error(
        suggestion
          ? `warning: unknown option '${arg}' — did you mean '${suggestion}'?`
          : `warning: unknown option '${arg}'`,
      );
    }
    opts.parseError = true;
  }

  // jsx-dev 단축어
  if (opts.jsxDev) opts.jsx = 'automatic-dev';

  // esbuild legacy alias normalize: `--jsx=transform` / `--jsx=preserve` → classic.
  // docs/CONFIG.md 가 명시한 CLI vocab (preserve/transform/automatic) 을 strict NAPI vocab
  // (classic/automatic/automatic-dev) 로 변환. JS API 는 이 정규화를 받지 않고 strict union
  // type 만 허용 — CLI argv 의 raw string 만 esbuild 호환을 위해 관대하게 처리.
  if (opts.jsx === 'transform' || opts.jsx === 'preserve') opts.jsx = 'classic';

  // drop 처리
  for (const d of opts.drop) {
    if (d === 'console') opts.define['console.log'] = 'undefined';
    if (d === 'debugger') opts.define['debugger'] = '';
  }

  return opts;
}

function formatTokenizeOutput(tokens, format) {
  if (format === 'json') {
    return `${JSON.stringify(tokens, null, 2)}\n`;
  }
  return tokens
    .map((token) => {
      const loc = `${token.line + 1}:${token.column + 1}`;
      const span = `${token.start}-${token.end}`;
      const text = token.text.length > 0 ? ` ${JSON.stringify(token.text)}` : '';
      return `${loc} ${span} ${token.kind}${text}`;
    })
    .join('\n')
    .concat('\n');
}

// ─── 파일 출력 ───

// realpathSync 가 throw 하면 (출력 파일은 보통 미존재) lexical resolve 로 fallback.
// Zig 측 (src/main.zig) 도 같은 전략을 쓴다 — 입력은 심볼릭 링크 해석, 출력은 일반적으로 미존재.
function safeRealpath(p) {
  try {
    return realpathSync(p);
  } catch {
    return resolve(p);
  }
}

/**
 * BuildResult / NAPI diag 의 errors / warnings 를 stderr 로 출력.
 * `logLevel === 'silent'` 면 출력 안 함, `'error'` 면 errors 만.
 * `specifier` 는 NAPI 가 diag suggestion 으로 노출하는 import specifier.
 */
function printResultDiagnostics(result, logLevel, logLimit) {
  const visible = (diagnostics) => (logLimit > 0 ? diagnostics.slice(0, logLimit) : diagnostics);
  if (result.errors.length > 0 && logLevel !== 'silent') {
    for (const err of visible(result.errors)) {
      console.error(`error: ${formatError(err)}`);
      const places = stackPlaces(err);
      if (places) console.error(places);
    }
  }
  if (result.warnings.length > 0 && logLevel !== 'silent' && logLevel !== 'error') {
    for (const warn of visible(result.warnings)) {
      console.error(`warning: ${formatError(warn)}`);
    }
  }
}

function isBrowserLikePlatform(platform) {
  return platform === undefined || platform === 'browser' || platform === 'react-native';
}

function injectDefaultNodeEnvDefine(opts) {
  if (opts.define['process.env.NODE_ENV'] !== undefined) return;

  const appBrowserCommand = opts.appCommand === 'dev' || opts.appCommand === 'build';
  const browserBundle = opts.bundle && (isBrowserLikePlatform(opts.platform) || opts.minifySyntax);
  if (!appBrowserCommand && !browserBundle) return;

  const isDev = opts.appCommand === 'dev' || opts.serve || opts.watch;
  opts.define['process.env.NODE_ENV'] = isDev ? '"development"' : '"production"';
}

function normalizeServerHost(host) {
  if (host === true) return '0.0.0.0';
  if (typeof host === 'string' && host.length > 0) return host;
  return undefined;
}

function mergeServerConfigIntoOpts(opts, config) {
  const server = config?.server;
  if (!server || typeof server !== 'object') return;

  if (opts.port === undefined && Number.isInteger(server.port)) {
    opts.port = server.port;
  }
  // An empty `--host=` asks for every interface, unless the config names one.
  if (!opts.host) {
    const host = normalizeServerHost(server.host);
    if (host !== undefined) opts.host = host;
  }
  if (opts.allowedHosts.length === 0 && Array.isArray(server.allowedHosts)) {
    opts.allowedHosts = server.allowedHosts.filter((host) => typeof host === 'string');
  }
  if (opts.strictPort === false && server.strictPort === true) {
    opts.strictPort = true;
  }
  if (opts.open === false && server.open === true) {
    opts.open = true;
  }
}

function applyServerDefaults(opts) {
  // The React Native server has defaults of its own, the ones its apps connect to.
  if (opts.appCommand === 'dev' && opts.platform === 'react-native') return;
  if (opts.port === undefined) opts.port = 12300;
  if (opts.host === undefined) opts.host = 'localhost';
}

function isPortInUseError(err) {
  const code = err?.code;
  const message = String(err?.message ?? err);
  return code === 'EADDRINUSE' || /address already in use|port .*in use/i.test(message);
}

async function resolveServePort(opts, start) {
  let port = opts.port;
  for (;;) {
    try {
      const server = await start(port);
      opts.port = port;
      return server;
    } catch (err) {
      if (opts.strictPort || !isPortInUseError(err)) throw err;
      port += 1;
    }
  }
}

/** The folder of the app that `entry` belongs to, which has the config and the `.env` files. */
function reactNativeRoot(entry) {
  const start = dirname(resolve(entry));
  for (let dir = start; ; dir = dirname(dir)) {
    if (findConfigPath(dir) || existsSync(join(dir, 'package.json'))) return dir;
    if (dir === process.cwd() || dir === dirname(dir)) return start;
  }
}

function getAutoConfigSearchDir(opts) {
  if (opts.appCommand === 'dev' || opts.appCommand === 'build') {
    return resolve(opts.appRoot ?? '.');
  }
  return process.cwd();
}

/**
 * RFC #3833 v3 D1a'' (caller-side pre-warm) helper — runAppBuild/runAppDev 가
 * 공유. 사용자 explicit `plugins: [css({postcss:{...}})]` 의 옵션을 추출해
 * prepare 단계의 `postcssOverride` 로 전달. buildAppSync 의 sync dispatcher ×
 * async cssOnLoad 충돌 회피 — Vite/esbuild 의 main thread pre-process → sync
 * bundle 패턴.
 *
 * 분기:
 *   1. disabled:true     → explicit PostCSS 끄기 (override={plugins:[]} 로
 *                          auto-discover 도 차단, prepare 가 length 0 skip)
 *   2. postcss 명시       → presence check, plugins ?? [] 정규화. options-only
 *                          override 도 explicit no-op (Vite inline override
 *                          시맨틱)
 *   3. 둘 다 없으면       → override=null → prepare 가 auto-discover path
 *
 * **findLast**: 미래 default `css()` prepend 와 user override 가 동시 존재 시
 * 마지막 등록이 winner (Vite plugins 순서 의미). sentinel `__cssOptions` 는
 * runtime 위장 방어 0 — 의도 매치용.
 *
 * @param {Array<{name?:string,__cssOptions?:object}>} plugins
 * @returns {{plugins: unknown[], options: Record<string,unknown> | undefined} | null}
 */
/**
 * sentinel `__cssOptions` 보유 css plugin 의 raw options 추출. 매치 안 되면 null.
 * extractCssPostcssOverride / extractCssAutoDiscoverRoot 의 공통 helper.
 */
function extractCssOptions(plugins) {
  const cssPlugin = plugins.findLast(
    // 두 항 모두 optional chain — predicate 순서 변경 시 null/undefined deref 회귀
    // 차단 (/code-review max #1 latent finding).
    (p) => p?.name === '@zntc/web/css' && p?.__cssOptions !== undefined,
  );
  return cssPlugin?.__cssOptions ?? null;
}

function extractCssPostcssOverride(plugins) {
  const opts = extractCssOptions(plugins);
  if (!opts) return null;
  if (opts.disabled === true) return { plugins: [], options: undefined };
  if (opts.postcss) {
    return {
      plugins: opts.postcss.plugins ?? [],
      options: opts.postcss.options,
      // issue #3851 — css({root}) 의 root 가 caller-pre-warm path 에서 silent
      // ignore 였던 회귀 fix. override path 의 postcss require base 로 routing.
      // mode 는 override.plugins 명시 시 loadPostcssConfig 미호출이라 무의미 —
      // routing 안 함 (사용자가 root 와 mode 둘 다 명시한 경우 mode 는 onLoad
      // 의 dispatcher path 에서만 의미 있었음, caller-pre-warm 에선 dead).
      root: opts.root,
    };
  }
  return null;
}

/**
 * issue #3857 — `css({root})` 단독 명시 (postcss override 없이) 시 root 가
 * auto-discover path 의 findPostcssConfig 시작 base 로 사용되게 caller 가 전달.
 * monorepo edge: postcss.config 가 monorepo root 에 있고 app 이 sub-package
 * 인 경우 사용자가 root='/monorepo-root' 명시.
 *
 * - opts.disabled 면 null (자동발견 차단은 disabled true 의 책임)
 * - opts.postcss truthy 면 null (override path 가 root 직접 routing)
 * - opts.root 만 있으면 그것 반환
 */
function extractCssAutoDiscoverRoot(plugins) {
  const opts = extractCssOptions(plugins);
  if (!opts || opts.disabled === true) return null;
  if (opts.postcss) return null;
  // /code-review max #3/#4: type/empty guard — non-string 또는 빈 string 거부.
  // findPostcssConfig(non-string) → TypeError, findPostcssConfig('') → cwd 기준
  // wrong-base search. 사용자 invalid 입력은 silent null (auto-discover skip).
  if (typeof opts.root !== 'string' || opts.root.length === 0) return null;
  return opts.root;
}

/**
 * RFC #3833 v3 D1a'' — caller-pre-warm sentinel (`__cssOptions !== undefined`)
 * 가진 css plugin 을 native dispatcher plugin chain 에서 제거.
 *
 * Caller paths:
 *   - **runAppBuild**: buildAppSync 의 sync dispatcher 가 async onLoad 받으면
 *     syncPluginPromiseFailure → BundleFailed. 본 helper 로 dispatch 차단.
 *   - **buildBundleOptions** (runBundle/watch/runServe): native async dispatcher
 *     가 onLoad 호출 → prepare 와 같은 PostCSS 두 번 실행 (double-pass). 본
 *     helper 로 dispatch 차단.
 *
 * **runAppDev 는 본 helper 미경유** — controller (createAppDevController) 에
 * postcssOverride 만 전달, plugin chain 자체는 runServe → buildBundleOptions
 * 경로에서 처리. 따라서 dev path 의 filter 는 buildBundleOptions 가 cover.
 *
 * extractCssPostcssOverride 와 동일 sentinel match 조건 (predicate 일관) —
 * drift 위험 차단.
 *
 * @param {Array<{name?:string,__cssOptions?:object}>} plugins
 * @returns {Array<unknown>} caller-pre-warm 활성 css plugin 제거된 새 array
 */
function dropCallerPreWarmedCssPlugin(plugins) {
  return plugins.filter((p) => !(p?.name === '@zntc/web/css' && p?.__cssOptions !== undefined));
}

/** A flag that a page cannot use is an error: nobody should have to find out in a browser. */
function refuseForPage(opts) {
  const refused = [
    ...unusedFlags(opts._usedFlags, `zntc ${opts.appCommand}`),
    ...refusedPageOptions(opts),
  ];
  if (refused.length > 0) throw new Error(refused.join('\n'));
}

/** The plugins of the config and those of --plugin. */
async function collectPlugins(opts, config) {
  const plugins = Array.isArray(config?.plugins) ? [...config.plugins] : [];
  for (const pluginPath of opts.pluginPaths) {
    // importAndResolveDefault 는 pathToFileURL 으로 Windows 경로를 안전하게 처리하고
    // ENOENT/객체 검증을 통일한다 (config-loader 와 공유).
    const loaded = await importAndResolveDefault(resolve(pluginPath));
    if (Array.isArray(loaded.plugins)) plugins.push(...loaded.plugins);
    else if (typeof loaded.setup === 'function') plugins.push(loaded);
  }
  return plugins;
}

async function runAppBuild(opts, config, configEnv) {
  refuseForPage(opts);
  opts.splitting ??= true;
  const appPlugins = await collectPlugins(opts, config);
  opts._resolvedPlugins = appPlugins;
  // Everything a bundle can have. dropCallerPreWarmedCssPlugin 은 sentinel 가진 css plugin 을 항상
  // 제거한다 (조건부 분기는 `__cssOptions` 에 새 키만 있을 때 BundleFailed 회귀).
  const options = await buildBundleOptions(opts, config, { filterCallerPreWarmCss: true });
  // A config that 'zntc dev' reads as well.
  for (const name of DEVELOPMENT_OPTIONS) delete options[name];
  const web = await loadWebModule();
  const root = resolve(opts.appRoot ?? '.');
  const outdir = resolve(opts.outdir ?? join(root, 'dist'));
  // RFC #3833 v3 D1a'' caller-side pre-warm — extractCssPostcssOverride helper 참조.
  const postcssOverride = extractCssPostcssOverride(appPlugins);
  // issue #3857 — css({root}) 단독 명시 시 findPostcssConfig search base
  // (monorepo edge: app 이 sub-package, postcss.config 가 monorepo root).
  const cssAutoDiscoverRoot = extractCssAutoDiscoverRoot(appPlugins);
  const outsideStyles = new web.OutsideStyles(root);
  const prepareStyles = (previous) =>
    web.prepareAppCssPipelineRoot(
      root,
      outdir,
      configEnv,
      opts.logLevel,
      'build',
      { fallbackRequire: requireFromCli, cliNodeModules },
      {
        postcssOverride,
        cssAutoDiscoverRoot,
        outsideStyles,
        ...(previous && {
          existingTempRoot: previous.tempRoot,
          dirtyPaths: [],
          cache: previous.cache,
        }),
      },
    );
  const bundle = (pipeline, unpreparedStyles) =>
    buildAppSync({
      ...options,
      root: pipeline?.tempRoot ?? root,
      // The same folder in the private copy of the sources.
      outbase:
        options.outbase && pipeline
          ? join(pipeline.tempRoot, relative(root, resolve(options.outbase)))
          : options.outbase,
      _sourceCopy: pipeline?.sourceCopy,
      _unpreparedStyles: unpreparedStyles,
      _usesPostcss: pipeline?.usesPostcss,
      outdir,
      clean: opts.clean,
      allowOverwrite: opts.allowOverwrite,
      _configInputs: [
        ...(opts._configInputs ?? []),
        join(root, opts.entryHtml ?? 'index.html'),
        ...(pipeline?.sourceInputs ?? []),
        ...(pipeline?.postcssDeps ?? []),
      ],
      entryHtml: opts.entryHtml ?? 'index.html',
      publicDir: web.resolvePublicDir(root, opts.publicDir),
      base: opts.base ?? opts.publicPath ?? '/',
      mode: configEnv.mode,
      envDir: opts.envDir,
      envPrefixes: opts.envPrefixes,
      _envValues: opts._envValues,
    });
  let pipeline = null;
  try {
    pipeline = await prepareStyles(null);
    // Only the bundler knows which stylesheets the app uses from outside its directory. It
    // writes nothing until all of them are prepared. One that cannot be is an error.
    let result;
    for (let repeat = true; repeat; ) {
      const found = [];
      result = bundle(pipeline, found);
      if (found.length === 0) break;
      repeat = outsideStyles.adopt(found, {
        copyRoot: pipeline?.tempRoot ?? null,
        usesPostcss: pipeline?.usesPostcss ?? false,
      });
      if (repeat) pipeline = await prepareStyles(pipeline);
      else result = bundle(pipeline, undefined);
    }
    printResultDiagnostics(result, opts.logLevel, opts.logLimit);
    reportMetafile(opts, result);
    const { warnings: htmlWarnings } = web.applyHtmlEnvTokens(outdir, opts._htmlEnv);
    if (opts.logLevel !== 'silent') {
      for (const w of htmlWarnings) console.error(`[html-env] ${w}`);
      console.error(`[build] wrote ${result.outputCount ?? 0} files to ${outdir}`);
    }
    printProfile(opts);
    return result;
  } catch (err) {
    throw web.blameOriginals(err);
  } finally {
    if (pipeline) web.cleanupPostcssTempRoot(pipeline.tempRoot);
  }
}

// HMR_MSG / APP_DEV_HMR_*_PATH / createHmrChannel 등은 @zntc/server 가 source
// of truth. dev/preview/build app 모드의 lazy load 한 web 모듈을 통해 접근
// (web 의 dist 에 server 가 inline). #2539 PR #6a cut over.

async function runAppDev(opts, config, configEnv) {
  refuseForPage(opts);
  printZntcBanner({
    flavor: 'web',
    version: getCliVersion(),
    silent: opts.logLevel === 'silent',
  });
  const web = await loadWebModule();
  const root = resolve(opts.appRoot ?? '.');
  // Our own directory still holds what an earlier session served, including files
  // that were deleted since. A directory chosen by the user needs --clean.
  if (!opts.outdir && !resumedWatch) opts.clean = true;
  opts.outdir = opts.outdir || join(root, '.zntc-dev');
  const devUserPlugins = await collectPlugins(opts, config);
  const appDev = web.createAppDevController(
    {
      ...opts,
      postcssOverride: extractCssPostcssOverride(devUserPlugins),
      // issue #3857 — css({root}) 단독 명시 (postcss override 없이) 시 root 를
      // findPostcssConfig 의 search base 로 전달. monorepo 의 sub-package app
      // 이 monorepo root 의 postcss.config 참조하는 시나리오.
      cssAutoDiscoverRoot: extractCssAutoDiscoverRoot(devUserPlugins),
    },
    root,
    configEnv,
    { fallbackRequire: requireFromCli, cliNodeModules },
  );
  const prepared = await appDev.prepare().catch((err) => {
    throw web.blameOriginals(err);
  });
  opts._protectedInputs = prepared.protectedInputs;
  opts._sourceCopy = prepared.sourceCopy;
  opts.clean = false; // Only the initial prepare owns directory cleanup.

  opts.entryPoints = prepared.entryPaths;
  opts.publicPath = appDev.base;
  // Lazy chunks can bring stylesheets of their own, which need separate names.
  const lazy = opts.lazy === true || process.env.ZNTC_LAZY === '1';
  opts.cssNames = lazy ? `${web.APP_DEV_BUNDLE_CSS}-[name]` : web.APP_DEV_BUNDLE_CSS;
  opts.define = { ...envToDefine(opts._envValues, configEnv.mode, appDev.base), ...opts.define };
  opts.serveDir = opts.outdir;
  // Also for the modules that an edit sends.
  opts.sourcemap = true;
  // issue #3858 — runServe 의 watchFolders 자동 set 위해 app root 를 stash.
  // opts.serveDir 은 outdir(`.zntc-dev`) 이라 사용자 source code root 가 아님 —
  // 별도 channel 필요.
  opts._appWatchRoot = root;
  // issue #3852 — runAppDev 가 collect 한 plugin 을 stash → runServe 의
  // buildBundleOptions 가 재import 안 함. ESM cache hit 라 시맨틱 회귀는 0 였지만
  // perf + cache invalidate edge 안전.
  opts._resolvedPlugins = devUserPlugins;

  return runServe(opts, config, { appDev });
}

// app 모드 (dev/preview/build) 에서만 @zntc/web 을 lazy import. bundle/transpile/watch
// 모드에서는 web 패키지를 받지 않은 사용자도 동작해야 하기에 정적 import 회피.
let webModulePromise = null;
async function loadWebModule() {
  if (webModulePromise) return webModulePromise;
  webModulePromise = (async () => {
    try {
      return await import('@zntc/web');
    } catch (err) {
      const code = err?.code;
      const message = String(err?.message ?? '');
      if (code === 'ERR_MODULE_NOT_FOUND' || /Cannot find package "@zntc\/web"/.test(message)) {
        console.error(
          'error: @zntc/web 패키지가 필요합니다 (zntc dev / preview / build app 모드).',
        );
        console.error('');
        console.error('help: install with `bun add -D @zntc/web` 또는 `npm i -D @zntc/web`.');
        process.exit(1);
      }
      // @zntc/web 의 module 평가가 dev-overlay-client.raw.js 를 readFileSync 한다
      // (#2538 4-3). dist 가 incomplete 한 경우 (build:bundle 의 copy 누락 / 일부만
      // 추출된 tarball) 가 ENOENT 로 throw — 친절 핸들 분기.
      if (code === 'ENOENT' && /dev-overlay-client\.raw\.js/.test(message)) {
        console.error('error: @zntc/web 의 dist/dev-overlay-client.raw.js 가 누락됐습니다.');
        console.error('');
        console.error(
          'help: `bun --cwd <repo>/packages/web run build` 로 재빌드하거나 @zntc/web 을 재설치하세요.',
        );
        process.exit(1);
      }
      throw err;
    }
  })();
  return webModulePromise;
}

// RN 모드 (`zntc bundle --platform=react-native`) — @zntc/react-native 을 lazy
// import. transpile/bundle 일반 사용자는 web 처럼 영향 0 (#2540 PR #7).
let rnModulePromise = null;
async function loadRnModule() {
  if (rnModulePromise) return rnModulePromise;
  rnModulePromise = (async () => {
    try {
      return await import('@zntc/react-native');
    } catch (err) {
      const code = err?.code;
      const message = String(err?.message ?? '');
      if (
        code === 'ERR_MODULE_NOT_FOUND' ||
        /Cannot find package "@zntc\/react-native"/.test(message)
      ) {
        console.error(
          'error: @zntc/react-native 패키지가 필요합니다 (zntc bundle --platform=react-native).',
        );
        console.error('');
        console.error(
          'help: install with `bun add -D @zntc/react-native` 또는 `npm i -D @zntc/react-native`.',
        );
        process.exit(1);
      }
      throw err;
    }
  })();
  return rnModulePromise;
}

/**
 * RN CLI 호환 미지원 영역 — graph-bundler 전용 옵션을 지정해도 zntc 가 처리 못 함을
 * 한 줄 stderr 로 알림. silent drop 방지 (#2605 audit P0).
 */
function warnRnBundleUnsupported(opts) {
  const map = {
    unstableTransformProfile: '--unstable-transform-profile',
    transformOptions: '--transform-option',
    resolverOptions: '--resolver-option',
  };
  for (const [key, flag] of Object.entries(map)) {
    const v = opts[key];
    if (v === undefined) continue;
    if (typeof v === 'object' && Object.keys(v).length === 0) continue;
    process.stderr.write(`[zntc:rn-bundle] ${flag} (zntc 미지원, ignore)\n`);
  }
}

async function runRnBundle(opts, config) {
  const rn = await loadRnModule();
  const cfg = config ?? {};
  const projectRoot = resolve(opts.rnProjectRoot ?? cfg.projectRoot ?? cfg.root ?? '.');
  const entry = opts.entryPoints?.[0];
  if (!entry) {
    console.error(
      'error: zntc bundle --platform=react-native 는 entry point 가 필요합니다 (예: `zntc bundle index.ts --platform=react-native`)',
    );
    process.exit(1);
  }
  warnRnBundleUnsupported(opts);
  const rnPlatform = opts.rnPlatform === 'android' ? 'android' : 'ios';
  applySingleFileDynamicImportDefault(opts);

  // RN CLI 호환 — `--bundle-output X` 가 `--outfile X` 와 동일 의미. 양쪽 다 받되
  // 명시 우선순위: --outfile > --bundle-output. 둘 다 미지정 시 in-memory.
  const outfile = opts.outfile ?? opts.bundleOutput;
  // 파일이 여러 개인 출력. React Native 에서 나눌 수 있는 형식인지는 네이티브가 정한다.
  const severalFiles = Boolean(opts.splitting || opts.preserveModules) && !opts.devMode;
  if (severalFiles && opts.hermesBytecode) {
    throw new Error('--hermes-bytecode compiles one file, not a build with --splitting');
  }

  // `--sourcemap-output` 또는 `--source-map-url` 이 명시되면 sourcemap 자동 활성.
  // bungae build.ts L38-79 와 동일 패턴 — caller-side write 로 path 처리.
  const wantsSourcemap = Boolean(opts.sourcemap || opts.sourcemapOutput || opts.sourceMapUrl);

  // outfile 명시 + 추가 path 옵션 (sourcemapOutput / sourceMapUrl / bundleEncoding /
  // sourcemapSourcesRoot / sourcemapUseAbsolutePath / hermesBytecode) 있으면
  // caller-side 로 직접 write — NAPI write:true 회피 후 sourcemap 후처리.
  if (opts.hermesBytecode && !outfile) {
    throw new Error('--hermes-bytecode needs an output file (--bundle-output or -o)');
  }
  const callerWrite =
    outfile &&
    (opts.hermesBytecode ||
      opts.sourcemapOutput ||
      opts.sourceMapUrl ||
      opts.bundleEncoding ||
      typeof opts.sourcemapSourcesRoot === 'string' ||
      opts.sourcemapUseAbsolutePath === true);

  const extra = buildRnBundleExtra(cfg, opts);
  const result = await rn.bundleRn({
    entry,
    projectRoot,
    rnPlatform,
    dev: Boolean(opts.devMode),
    sourcemap: wantsSourcemap,
    minify:
      opts.minify || opts.minifyWhitespace || opts.minifyIdentifiers || opts.minifySyntax || false,
    dropConsole: opts.drop.includes('console'),
    dropDebugger: opts.drop.includes('debugger'),
    extra,
    override: buildRnBundleOverride({
      config: cfg,
      opts,
      override: {
        ...(severalFiles
          ? {
              splitting: opts.splitting,
              preserveModules: opts.preserveModules,
              preserveModulesRoot: opts.preserveModulesRoot,
              format: opts.format,
              outdir: opts.outdir,
              // The preset puts them into the one file.
              inlineDynamicImports: opts.inlineDynamicImports ?? false,
            }
          : outfile
            ? { outfile }
            : {}),
        write: false,
        allowOverwrite: opts.allowOverwrite,
        _configInputs: opts._configInputs,
      },
    }),
  });

  // React Native has cycles of its own that no app can break, and Xcode lists every warning.
  const warnings = result.warnings.filter(
    ({ code, location }) =>
      code !== 'circular_dependency' || !/[\\/]node_modules[\\/]/.test(location?.file ?? ''),
  );
  printResultDiagnostics({ errors: result.errors, warnings }, opts.logLevel);

  // Publish the RN bundle, map and registered assets as one checked layout.
  if (!result.hasErrors && result.errors.length === 0) {
    const registered = result.rnAssetMetadata ?? [];
    const written = severalFiles ? opts.outdir : outfile;
    const files = written ? withoutRegisteredAssets(result.outputFiles, registered) : [];
    let mapFile;
    if (callerWrite && !severalFiles && files.length) {
      const mapPath = opts.sourcemapOutput
        ? resolve(opts.sourcemapOutput)
        : `${resolve(outfile)}.map`;
      const sourceMappingURL = opts.sourceMapUrl ?? basename(mapPath);
      let bundleCode = files[0].text;
      const mapIndex = wantsSourcemap
        ? files.findIndex((file) => file.path === files[0].path + '.map')
        : -1;
      if (mapIndex !== -1) {
        const [map] = files.splice(mapIndex, 1);
        // The link of the bundler expects the map next to the bundle.
        bundleCode = bundleCode.replace(
          /\/\/# sourceMappingURL=[^\n]*\n((?:\/\/# debugId=[^\n]*\n)?)$/,
          '$1',
        );
        bundleCode = `${bundleCode.trimEnd()}\n//# sourceMappingURL=${sourceMappingURL}\n`;
        const mapJson = rn.postProcessSourceMap(map.text, {
          sourceRoot: opts.sourcemapSourcesRoot,
          useAbsolutePath: opts.sourcemapUseAbsolutePath === true,
          projectRoot,
        });
        mapFile = { path: mapPath, contents: Buffer.from(mapJson) };
      }
      let contents = Buffer.from(bundleCode, opts.bundleEncoding ?? 'utf-8');
      if (opts.hermesBytecode) {
        const compiled = await rn.compileHermesBytecode({
          projectRoot,
          code: bundleCode,
          map: mapFile?.contents,
          dev: Boolean(opts.devMode),
        });
        contents = compiled.bytecode;
        if (mapFile) mapFile.contents = Buffer.from(compiled.map);
      }
      files[0] = { path: files[0].path, contents };
    }
    const assetsDest = opts.assetsDest ? resolve(opts.assetsDest) : undefined;
    const { assetCatalogDest } = opts;
    const assets = planRnAssets({ assetsDest, assetCatalogDest, rnPlatform, assets: registered });
    if (outfile && !assetsDest && registered.length > 0 && opts.logLevel !== 'silent') {
      console.error(
        `warning: the bundle uses ${registered.length} asset(s). Pass --assets-dest to copy them`,
      );
    }
    if (assetsDest && assetCatalogDest && rnPlatform === 'ios') cleanAssetCatalog(assetCatalogDest);
    writeOutputArtifacts(
      files,
      severalFiles ? opts : { ...opts, outfile },
      files[0]?.path,
      buildInputs(result),
      mapFile,
      assets,
    );
    if (assetsDest && opts.logLevel !== 'silent') {
      const copied = assets.filter((file) => 'source' in file).length;
      console.error(`[bundle] copied ${copied} asset(s) to ${assetsDest}`);
    }
  }

  if (result.errors.length === 0 && opts.logLevel !== 'silent') {
    const target = (severalFiles ? opts.outdir : outfile) ?? '(in-memory)';
    console.error(`[bundle] react-native ${rnPlatform} ${target}`);
  }
  return result;
}

/** Who answers on the port. Binding does not tell: another address of it may still be free. */
function findPortOwner({ port, https, bundle }) {
  const address = { host: 'localhost', port, path: '/status', timeout: 2000 };
  return new Promise((done) => {
    const request = (https ? getHttps : get)(
      { ...address, rejectUnauthorized: false },
      (response) => {
        response.resume();
        const root = response.headers['x-react-native-project-root'];
        if (root === bundle.projectRoot) done('this project');
        else done(root ? `the dev server of ${root}` : 'another process');
      },
    );
    request.on('timeout', () => request.destroy(new Error('timeout')));
    request.on('error', ({ code }) => {
      done(code === 'ECONNREFUSED' || code === 'EADDRNOTAVAIL' ? undefined : 'another process');
    });
  });
}

/**
 * `zntc dev --platform=react-native` (#2605) — @zntc/react-native 의 serveRn lazy
 * import. cli-server-api / dev-middleware / RN runtime peer optional.
 */
async function runRnDev(opts, config) {
  const rn = await loadRnModule();
  const input = buildRnDevServerInput(opts, config);
  if (!input) {
    console.error(
      'error: zntc dev --platform=react-native 는 entry point 가 필요합니다 (예: `zntc dev index.js --platform=react-native`)',
    );
    process.exit(1);
  }
  // `run-ios` and `run-android` may have started one for the same app.
  const owner = await findPortOwner(input);
  if (owner === 'this project') {
    console.log(`A dev server for this project already runs on port ${input.port}.`);
    process.exit(0);
  }
  if (owner) {
    throw new Error(
      `port ${input.port} is used by ${owner}. Stop it, or choose another port with --port`,
    );
  }

  // banner / bundle log 모두 serveRn 내부가 출력 — version 만 주입.
  const handle = await rn.serveRn(rn.buildRnDevServerOptions(input), {
    silent: opts.logLevel === 'silent',
    version: getCliVersion(),
  });

  // serveRn owns SIGINT/SIGTERM and removes both listeners on stop.
  watchRestartInputs(opts, () => handle.stop());
}

async function runAppPreview(opts) {
  opts.serveDir = resolve(opts.previewDir ?? opts.outdir ?? 'dist');
  opts.outdir = undefined;
  opts.bundle = false;
  opts.watch = false;
  return runServe(opts, null);
}

/** Null when the rest of the address would lead to another server, as `@host` does. */
function proxyUrl(target, rest) {
  const url = URL.parse(target + rest);
  return url && url.host === URL.parse(target)?.host ? url : null;
}

function normalizeSpaFallback(value) {
  if (value === undefined || value === null || value === false || value === 'false') return null;
  const raw = value === true ? 'index.html' : String(value);
  return raw.startsWith('/') ? raw.slice(1) : raw;
}

function requestAcceptsHtml(accept) {
  if (!accept) return true;
  return accept.includes('text/html') || accept.includes('*/*');
}

function isExistingFile(path) {
  return existsSync(path) && statSync(path).isFile();
}

function looksLikeAssetPath(pathname) {
  return extname(pathname) !== '';
}

// ─── Transpile 모드 ───

/** Returns the number of errors. As with tsc, the code is written out even with semantic errors. */
async function runTranspile(opts) {
  if (opts.entryPoints.length > 1) throw new Error('several files need --bundle');
  let source;
  if (opts.stdin) {
    // stdin 읽기
    const chunks = [];
    for await (const chunk of process.stdin) chunks.push(chunk);
    source = Buffer.concat(chunks).toString();
  } else {
    source = readFileSync(resolve(opts.entryPoints[0]), 'utf8');
  }

  if (opts.tokenize) {
    const filename = opts.stdin ? 'stdin.ts' : opts.entryPoints[0];
    const tokens = tokenize(source, { filename });
    process.stdout.write(formatTokenizeOutput(tokens, opts.tokenizeFormat));
    return 0;
  }

  if (opts.profile.length > 0) {
    configureProfile(opts.profile, opts.profileLevel);
  }

  const configInputs = [];
  const result = transpile(source, {
    _configInputs: configInputs,
    filename: opts.stdin ? 'stdin.ts' : opts.entryPoints[0],
    sourcemap: opts.sourcemap,
    minify: opts.minify,
    minifyWhitespace: opts.minifyWhitespace,
    minifyIdentifiers: opts.minifyIdentifiers,
    minifySyntax: opts.minifySyntax,
    jsx: opts.jsx,
    jsxFactory: opts.jsxFactory,
    jsxFragment: opts.jsxFragment,
    jsxImportSource: opts.jsxImportSource,
    flow: opts.flow,
    jsxInJs: opts.jsxInJs,
    experimentalDecorators: opts.experimentalDecorators,
    emitDecoratorMetadata: opts.emitDecoratorMetadata,
    useDefineForClassFields: opts.useDefineForClassFields,
    verbatimModuleSyntax: opts.verbatimModuleSyntax,
    tsconfigPath: opts.project,
    asciiOnly: opts.asciiOnly,
    charsetUtf8: opts.charsetUtf8,
    quotes: opts.quotes,
    format: opts.format,
    outputExports: opts.outputExports,
    outfile: opts.outfile,
    platform: opts.platform,
    dropConsole: opts.drop.includes('console'),
    dropDebugger: opts.drop.includes('debugger'),
    dropLabels: opts.dropLabels.length > 0 ? opts.dropLabels : undefined,
    target: opts.target,
    browserslist: opts.browserslist,
    tsconfigRaw: opts.tsconfigRaw,
    stopAfter: opts.stopAfter,
  });

  // The addon warns about this for bundles.
  const [expected, kind] =
    { '.mjs': ['esm', 'an ES module'], '.cjs': ['cjs', 'CommonJS'] }[extname(opts.outfile ?? '')] ??
    [];
  if (expected && opts.format && opts.format !== expected && opts.logLevel !== 'silent') {
    console.error(
      `warning: ${opts.outfile}: the format is ${opts.format}, but Node reads this file as ${kind}`,
    );
  }

  if (opts.outfile || opts.outdir) {
    const name = basename(opts.entryPoints[0]).replace(/\.[^.]+$/, '.js');
    // 맵이 놓일 자리 — sources 를 그 자리 기준으로 적어야 브라우저가 원본을 찾는다.
    const outPath = opts.outfile ? resolve(opts.outfile) : join(resolve(opts.outdir), name);
    const { code, map } = finishTranspileSourcemap(result, outPath, opts.sourcemapMode);
    // transpile result.code / result.map 은 string — writeOutputArtifacts 는 contents
    // (Uint8Array) 를 받으므로 `Buffer.from` 으로 한 번 변환. 같은 메모리 backing 의
    // utf-8 byte view 라 추가 copy 없음.
    const outputFiles = [{ path: name, contents: Buffer.from(code) }];
    // outdir 로 낼 때도 맵을 함께 낸다 — 예전엔 outfile 일 때만 내서
    // `--outdir --sourcemap` 이 조용히 맵 없이 끝났다.
    if (map) {
      outputFiles.push({ path: name + '.map', contents: Buffer.from(map) });
    }
    writeOutputArtifacts(outputFiles, opts, name, configInputs);
  } else {
    process.stdout.write(result.code);
  }

  if (opts.profile.length > 0) {
    process.stderr.write(profileReport(opts.profileFormat ?? 'table'));
  }
  // Already rendered with code frames.
  if (result.errors && opts.logLevel !== 'silent') console.error(result.errors.trimEnd());
  return result.errors ? 1 : 0;
}

/**
 * transpile 결과의 소스맵을 출력 자리에 맞게 마무리한다.
 *
 * 셋 다 CLI 만 아는 것이라 여기서 한다 — 라이브러리 호출자는 출력 경로를
 * 스스로 정하므로 그쪽이 맡는다.
 *
 *  1. `sources` 를 **맵이 놓일 자리 기준**으로 고친다. 엔진은 넘겨받은 파일
 *     이름(대개 CWD 기준)을 그대로 적어서, `-o dist/x.js` 로 내면 브라우저가
 *     `dist/src/x.ts` 를 찾다 못 찾는다. tsc·esbuild 도 출력 기준으로 적는다.
 *  2. `file` 에 생성 파일 이름을 채운다 — 소스맵 v3 의 `file` 은 *생성된* 파일이다.
 *  3. 모드대로 마무리한다. linked(기본)는 `//# sourceMappingURL=` 주석을 붙이고,
 *     external 은 맵만 내고 주석은 안 붙이며, inline 은 맵을 파일로 내지 않고
 *     data URL 로 코드에 심는다. 예전에는 어느 모드든 주석이 안 붙어, 맵을 내고도
 *     브라우저가 찾지 못했다(inline 인데 .map 파일이 따로 나오기도 했다).
 */
function finishTranspileSourcemap(result, outPath, mode) {
  if (!result.map) return { code: result.code, map: null };
  let json;
  try {
    json = JSON.parse(result.map);
  } catch {
    return { code: result.code, map: result.map }; // 못 읽으면 손대지 않는다
  }
  json.file = basename(outPath);
  const outDirAbs = dirname(outPath);
  json.sources = (json.sources ?? []).map((src) => {
    if (!src || src.startsWith('data:')) return src;
    const abs = isAbsolute(src) ? src : resolve(src);
    const rel = relative(outDirAbs, abs).split(sep).join('/');
    return rel.startsWith('.') ? rel : './' + rel;
  });
  const text = JSON.stringify(json);

  if (mode === 'inline') {
    const url = 'data:application/json;base64,' + Buffer.from(text).toString('base64');
    return { code: appendSourceMappingURL(result.code, url), map: null };
  }
  if (mode === 'external') return { code: result.code, map: text };
  const mapUrl = encodeURI(basename(outPath)).replace(/[#?]/g, encodeURIComponent) + '.map';
  return { code: appendSourceMappingURL(result.code, mapUrl), map: text };
}

function appendSourceMappingURL(code, url) {
  if (code.includes('//# sourceMappingURL=')) return code;
  return code.replace(/\n*$/, '\n') + '//# sourceMappingURL=' + url + '\n';
}

// ─── Bundle 모드 ───

function cliContext(opts) {
  const command = opts.serve ? 'serve' : opts.watch ? 'watch' : 'bundle';
  const mode = opts.mode ?? (command === 'bundle' ? 'production' : 'development');
  return { command, mode };
}

// Package values override inherited root values. An explicit --env-dir selects
// one shared directory relative to the invoking CLI, including for inline entries.
function loadCliEnvironment(opts, cwd, onInput, parent) {
  const { command, mode } = cliContext(opts);
  const envDir = opts.envDir ? resolve(opts.envDir) : cwd;
  if (parent?.envDir === envDir) return parent;
  // Zig fills the independent file-only HTML view during the same read.
  const htmlEnv =
    opts.appCommand === 'build' || opts.appCommand === 'dev' ? { ...parent?.htmlEnv } : undefined;
  const local = loadEnvForCli(mode, envDir, opts.envPrefixes, onInput, htmlEnv);
  const dotenvVars = parent ? { ...parent.dotenvVars, ...local } : local;
  const env = { command, mode, env: { ...process.env, ...dotenvVars } };
  return { env, envDir, dotenvVars, htmlEnv };
}

// Explicit config files stand alone. Workspace directories and normal auto
// discovery both load the base and mode configs in that order, including extends.
function findDirectoryConfig(cwd, mode, onInput, explicit) {
  const configPath = explicit ?? findConfigPath(cwd, onInput);
  const modeConfigPath = explicit ? null : findModeConfigPath(cwd, mode, onInput);
  return configPath || modeConfigPath ? { configPath, modeConfigPath } : null;
}

async function loadDirectoryConfig(paths, env, onInput) {
  if (!paths) return null;
  const { configPath, modeConfigPath } = paths;
  try {
    const baseConfig = configPath ? await loadConfig(configPath, env, onInput) : {};
    const modeConfig = modeConfigPath ? await loadConfig(modeConfigPath, env, onInput) : null;
    return modeConfig ? mergeUserConfigs(baseConfig, modeConfig) : baseConfig;
  } catch (err) {
    const reason = err instanceof Error ? err.message : String(err);
    throw new Error(`failed to load config — ${reason}`);
  }
}

const warnedForPage = new Set();

/** The part of a config that the command can use. What a page decides itself is only reported once. */
function configForCommand(opts, config) {
  const isPage =
    opts.appCommand === 'build' ||
    (opts.appCommand === 'dev' && (opts.platform ?? config?.platform) !== 'react-native');
  if (!config || !isPage) return config;
  const logLevel = opts.logLevel ?? config.logLevel;
  return configForPage(config, (message) => {
    if (logLevel === 'silent' || logLevel === 'error' || warnedForPage.has(message)) return;
    warnedForPage.add(message);
    console.error(`warning: ${message}`);
  });
}

function applyCliConfig(opts, config, environment) {
  mergeConfigIntoOpts(opts, config);
  if (opts.jsxDev) opts.jsx = 'automatic-dev';
  applyServerDefaults(opts);
  const { env, dotenvVars, envDir, htmlEnv } = environment;
  if (htmlEnv) {
    opts.envDir = envDir;
    opts._envValues = dotenvVars;
    opts._htmlEnv = htmlEnv;
  }
  // App builds resolve the raw option and emit their own defines in Zig.
  // Web dev uses the same prefix for its watcher, HTML and request routing.
  if (!opts.appCommand || (opts.appCommand === 'dev' && opts.platform === 'react-native')) {
    const base = normalizeAppBase(opts.base ?? opts.publicPath ?? '/');
    opts.define = { ...envToDefine(dotenvVars, env.mode, base), ...opts.define };
  }
  injectDefaultNodeEnvDefine(opts);
}

function missingEntry(opts) {
  if (opts.entryPoints.length || opts.stdin || opts.appCommand) return false;
  // While saving a config that supplies the entry, a restart can see no
  // entries at all. Let main keep polling the discovered config candidates.
  if (resumedWatch && opts.bundle) throw new Error('no entryPoints in the current configuration');
  return !opts.serve;
}

/**
 * CLI > config 우선순위로 BuildOptions 머지.
 *
 * - scalar/string: CLI 가 undefined 면 config 사용
 * - boolean (default=false): CLI 가 false 면 config=true 만 적용 (`minify`, `sourcemap` 등)
 * - boolean (default=true): CLI 가 true 면 config=false 만 적용 (`sourcesContent`, `treeShaking` 등)
 *   ※ CLI 가 명시적으로 default 값을 줬는지 (--no-minify 같은) 구분 못 하는 한계 존재.
 *      함수형 config (#2103) 에서 정밀한 우선순위 적용 예정.
 * - 배열: CLI 가 비어있으면 config 사용
 * - 객체 (define/alias/loader): shallow merge (config defaults + CLI override)
 *
 * 키 5그룹은 손-유지(머지 분류가 FLAG_REGISTRY kind/TS type 어디에도 기계적
 * 으로 없는 큐레이션 정책이라 순수 파생 불가 — 2회 실측 회귀로 확인). 대신
 * `zntc-cli-schema-sync.test.ts` 가 drift-guard: config-mergeable BuildOption
 * flag 가 여기 누락되면 CI 가 loud fail (이전 silent-무시 footgun 해소).
 */
function mergeConfigIntoOpts(opts, config) {
  if (!config) return opts;

  const SCALAR_KEYS = [
    'format',
    'platform',
    'target',
    'rnVersion',
    'moduleSpecifierMap',
    'cacheDir', // #4438 디스크 캐시 경로 (NAPI 가 disk_cache_dir 로 해석)
    'banner',
    'footer',
    'globalName',
    'publicPath',
    'entryNames',
    'chunkNames',
    'assetNames',
    'assetInlineLimit', // #4466 asset data URL 인라인 임계값 (숫자 scalar)
    'cssNames',
    'jsx',
    'jsxFactory',
    'jsxFragment',
    'jsxImportSource',
    'quotes',
    'preserveModulesRoot',
    'legalComments',
    'sourceRoot',
    'sourcemapMode',
    'jobs',
    'logLevel',
    'logLimit',
    'lineLimit',
    'minChunkSize',
    'outputExports',
    'outExtension',
    'metafile',
    'spaFallback',
    'outfile',
    'outdir',
    'outbase',
    'browserslist',
    'tsconfigRaw',
    'intro',
    'outro',
    'stopAfter',
    'profileLevel',
    'profileFormat',
    'runtimePolyfills',
    'coreJs',
    'tokenizeFormat',
    // #4223 — config.watchDelay 가 머지되도록(opts default=undefined, 소비처 `?? 16`).
    'watchDelay',
  ];
  for (const key of SCALAR_KEYS) {
    if (opts[key] === undefined && config[key] !== undefined) {
      opts[key] = config[key];
    }
  }

  // boolean default=false/undefined → config 가 true 면 적용. CLI 명시 false 를
  // 구분 못 하므로 함수형 config (#2103) 에서 정밀한 우선순위 적용 예정.
  const BOOL_KEYS = [
    'minify',
    'minifyWhitespace',
    'minifyIdentifiers',
    'minifySyntax',
    'sourcemap',
    'sourcemapDebugIds',
    'flow',
    'keepNames',
    'shimMissingExports',
    'preserveSymlinks',
    'resolveSymlinkSiblings',
    'disableHierarchicalLookup',
    'charsetUtf8',
    'asciiOnly',
    'jsxInJs',
    'jsxDev',
    'preserveModules',
    'packagesExternal',
    'allowOverwrite',
    'ignoreAnnotations',
    'jsxSideEffects',
    // drift-guard 가 검출한 silent-무시 버그 수정 (#2112 잔여): config 값이
    // 머지 안 되던 실 BuildOption bool.
    'analyze',
    'devMode',
    'diskCache', // #4438 디스크 캐시 활성 (NAPI 가 disk_cache_dir 로 해석)
  ];
  for (const key of BOOL_KEYS) {
    if ((opts[key] === false || opts[key] === undefined) && config[key] === true) {
      opts[key] = true;
    }
  }
  // default=true 옵션: CLI 가 default(true) 면 config=false 일 때만 false 로 내린다
  // (개별 키는 아래 배열 — 추가 시 여기만 갱신).
  for (const key of ['sourcesContent', 'treeShaking', 'scopeHoist', 'emitDiskSourcemap']) {
    if (opts[key] === true && config[key] === false) {
      opts[key] = false;
    }
  }

  // tristate bool: false 가 명시적 의미를 가져서 default 를 undefined 로 두는 키.
  // CLI 가 미지정(undefined)일 때만 config 값(true/false)을 채택한다 (CLI flag 우선).
  // inlineDynamicImports=false 의 single-file 보정은 applySingleFileDynamicImportDefault.
  // reactRefresh(#4223): `zntc dev` 는 default on(parseArgs 가 opts.reactRefresh=true) →
  //   그 경우 머지 skip(opts defined). build/transpile 은 opts undefined 라 config(true/
  //   false) 채택 — 이전 머지 리스트 누락으로 silent 무시되던 schema-drift 해소.
  // splitting: `zntc build` 는 기본이 true 라 false 도 전달해야 한다.
  // 데코레이터/클래스 필드/verbatimModuleSyntax: 미지정이면 tsconfig 값을 쓰므로 false 도 전달해야 한다.
  for (const key of [
    'splitting',
    'inlineDynamicImports',
    'reactRefresh',
    'experimentalDecorators',
    'emitDecoratorMetadata',
    'useDefineForClassFields',
    'verbatimModuleSyntax',
  ]) {
    if (opts[key] === undefined && config[key] !== undefined) {
      opts[key] = config[key];
    }
  }

  const ARRAY_KEYS = [
    'entryPoints',
    'external',
    'inject',
    'drop',
    'dropLabels',
    'pure',
    'resolveExtensions',
    'mainFields',
    'conditions',
    'nodePaths',
    'profile',
    'blockList',
    // drift-guard 검출 silent-무시 버그 수정 (#2112 잔여): 실 BuildOption array.
    'globalIdentifiers',
    'polyfills',
    'runBeforeMain',
    'watchFolders',
    'watchInclude',
    'watchExclude',
  ];
  for (const key of ARRAY_KEYS) {
    // opts[key] 미초기화([]가 아님) 가능 → 방어 (config 만 있으면 채택).
    if (
      Array.isArray(config[key]) &&
      config[key].length > 0 &&
      (!Array.isArray(opts[key]) || opts[key].length === 0)
    ) {
      opts[key] = [...config[key]];
    }
  }

  for (const key of ['define', 'alias', 'externalAlias', 'loader', 'globals', 'fallback']) {
    if (!config[key] || typeof config[key] !== 'object') continue;
    // `alias` 는 객체형(`Record<string,string>`) 외에 배열형(`Array<{find,replacement}>`,
    // Vite `resolve.alias`)도 받는다. 배열에 객체 스프레드를 하면 `{"0":{...}}` 같은 숫자
    // 키 객체가 되어 형태 자체가 깨진다 — 키 단위 머지는 객체형에만 의미가 있다.
    // 배열형은 순서가 곧 우선순위라 부분 머지 개념이 없으므로, CLI flag 가 없으면 config
    // 값을 그대로 쓰고 있으면 CLI 를 그대로 쓴다.
    if (Array.isArray(config[key])) {
      const cliHasEntries =
        opts[key] && typeof opts[key] === 'object' && Object.keys(opts[key]).length > 0;
      if (!cliHasEntries) opts[key] = [...config[key]];
      continue;
    }
    opts[key] = { ...config[key], ...opts[key] };
  }
  mergeServerConfigIntoOpts(opts, config);

  return opts;
}

function mergeCliRuntimeTargets(runtimePolyfills, runtimeTargetQueries) {
  if (!Array.isArray(runtimeTargetQueries) || runtimeTargetQueries.length === 0) {
    return runtimePolyfills;
  }
  if (runtimePolyfills === undefined || runtimePolyfills === 'off') return runtimePolyfills;
  const targets = runtimeTargetQueries;
  if (typeof runtimePolyfills === 'string') return { mode: runtimePolyfills, targets };
  if (runtimePolyfills && typeof runtimePolyfills === 'object') {
    return { ...runtimePolyfills, targets };
  }
  return runtimePolyfills;
}

/**
 * `runBundle` / `startBundleWatch` 가 공유하는 NAPI BuildOptions 생성 helper.
 * plugins 머지 + applySingleFileDynamicImportDefault + 옵션 매핑을 한 곳에 모아
 * runBundle (single-shot) 와 watch (incremental HMR, #3779) 의 옵션 drift 차단.
 */
async function buildBundleOptions(opts, config, { filterCallerPreWarmCss = false } = {}) {
  // issue #3852 — caller (runAppDev/runAppBuild) 가 이미 모았으면 재import 하지 않는다.
  const plugins = opts._resolvedPlugins ?? (await collectPlugins(opts, config));
  // RFC #3833 v3 D1a'' caller-side pre-warm — dropCallerPreWarmedCssPlugin helper
  // 로 sentinel 가진 css plugin 을 dispatcher chain 에서 제거. **app caller
  // (runServe with appDev) 만 적용** — bundle/transpile 모드 사용자가 css()
  // 명시한 경우 무조건 drop 하면 PostCSS 효과 0 silent regression (review #2).
  // app 모드만 caller-pre-warm 로 prepare 가 처리하므로 dispatcher dispatch 차단
  // 필요, bundle 모드는 native async dispatcher 가 onLoad 호출 (단 caller-pre-warm
  // 없어 PostCSS 적용 안 되지만 사용자 의도 그대로 dispatcher 에 전달).
  const dispatchPlugins = filterCallerPreWarmCss ? dropCallerPreWarmedCssPlugin(plugins) : plugins;

  applySingleFileDynamicImportDefault(opts);

  const options = {
    entryPoints: opts.entryPoints.map((e) => resolve(e)),
    // JS inputs require reloading the module graph. Native watch owns tsconfig
    // and source edits only, so it cannot publish with old JS options first.
    _configInputs: opts.watch ? undefined : opts._configInputs,
    _restartInputs: opts.watch ? opts._configInputs : undefined,
    _protectedInputs: opts._protectedInputs,
    _sourceCopy: opts._sourceCopy,
    // #3795/#3796 — watch handle 이 outdir 알아야 worker thread 의 createFile 가 정확한 위치에
    // 출력. `prepareNapiOptions` 가 build/buildSync 케이스에서 outdir 를 delete 하지만 watch()
    // wrapper (index.ts:3358) 가 명시 outdir 받아 NAPI 로 restore. 그러므로 BuildOptions 의
    // outdir/outfile 필드 자체는 enrich 해서 보내야 함.
    outdir: opts.outdir,
    outfile: opts.outfile,
    format: opts.format,
    platform: opts.platform,
    target: opts.target,
    // --rn-version: platform=react-native 함의 + RN 문서 기준 버전별 다운레벨 (NAPI 가 해석).
    rnVersion: opts.rnVersion,
    // #4438 디스크 캐시 opt-in: --disk-cache(활성) / --cache-dir <path>. NAPI 가 disk_cache_dir 로 해석.
    diskCache: opts.diskCache,
    cacheDir: opts.cacheDir,
    browserslist: opts.browserslist,
    external: opts.external,
    packagesExternal: opts.packagesExternal,
    // `--alias:K=V` 플래그 (webpack/rollup 스타일) — JS 옵션이 tsconfig paths 보다 우선 적용됨.
    alias: Object.keys(opts.alias).length > 0 ? opts.alias : undefined,
    // #4616 external 지정자를 다른 이름으로 방출 (rollup output.paths 대응).
    externalAlias:
      Object.keys(opts.externalAlias ?? {}).length > 0 ? opts.externalAlias : undefined,
    define: Object.keys(opts.define).length > 0 ? opts.define : undefined,
    loader: Object.keys(opts.loader).length > 0 ? opts.loader : undefined,
    minify: opts.minify,
    minifyWhitespace: opts.minifyWhitespace,
    minifyIdentifiers: opts.minifyIdentifiers,
    minifySyntax: opts.minifySyntax,
    splitting: opts.splitting,
    sourcemap: opts.sourcemap,
    sourcemapMode: opts.sourcemapMode,
    sourcemapDebugIds: opts.sourcemapDebugIds,
    sourcesContent: opts.sourcesContent,
    sourceRoot: opts.sourceRoot,
    treeShaking: opts.treeShaking,
    scopeHoist: opts.scopeHoist,
    moduleSpecifierMap: opts.moduleSpecifierMap,
    emitDiskSourcemap: opts.emitDiskSourcemap,
    fallback: normalizeFallback(opts.fallback),
    blockList: opts.blockList.length > 0 ? opts.blockList : undefined,
    minChunkSize: opts.minChunkSize,
    metafile: !!opts.metafile,
    keepNames: opts.keepNames,
    shimMissingExports: opts.shimMissingExports,
    preserveSymlinks: opts.preserveSymlinks,
    resolveSymlinkSiblings: opts.resolveSymlinkSiblings,
    disableHierarchicalLookup: opts.disableHierarchicalLookup,
    flow: opts.flow,
    jsxInJs: opts.jsxInJs,
    charsetUtf8: opts.charsetUtf8,
    asciiOnly: opts.asciiOnly,
    quotes: opts.quotes,
    drop: opts.drop.length > 0 ? opts.drop : undefined,
    dropLabels: opts.dropLabels.length > 0 ? opts.dropLabels : undefined,
    pure: opts.pure.length > 0 ? opts.pure : undefined,
    // bundle 모드도 transpile 과 동일하게 drop console/debugger 적용 (#2155).
    dropConsole: opts.drop.includes('console') || undefined,
    dropDebugger: opts.drop.includes('debugger') || undefined,
    useDefineForClassFields: opts.useDefineForClassFields,
    experimentalDecorators: opts.experimentalDecorators,
    emitDecoratorMetadata: opts.emitDecoratorMetadata,
    verbatimModuleSyntax: opts.verbatimModuleSyntax,
    preserveModules: opts.preserveModules,
    preserveModulesRoot: opts.preserveModulesRoot,
    inlineDynamicImports: opts.inlineDynamicImports,
    legalComments: opts.legalComments,
    logLevel: opts.logLevel,
    logLimit: opts.logLimit,
    lineLimit: opts.lineLimit,
    allowOverwrite: opts.allowOverwrite,
    outputExports: opts.outputExports,
    outExtension: opts.outExtension,
    resolveExtensions: opts.resolveExtensions.length > 0 ? opts.resolveExtensions : undefined,
    mainFields: opts.mainFields.length > 0 ? opts.mainFields : undefined,
    conditions: opts.conditions.length > 0 ? opts.conditions : undefined,
    nodePaths: opts.nodePaths.length > 0 ? opts.nodePaths : undefined,
    profile: opts.profile.length > 0 ? opts.profile : undefined,
    profileLevel: opts.profileLevel,
    profileFormat: opts.profileFormat,
    runtimePolyfills: mergeCliRuntimeTargets(opts.runtimePolyfills, opts.runtimeTargetQueries),
    coreJs: opts.coreJs,
    ignoreAnnotations: opts.ignoreAnnotations,
    jsxSideEffects: opts.jsxSideEffects,
    // NAPI 가 tsconfig paths / baseUrl 을 alias 로 변환해 resolver 에 주입하도록 전달.
    tsconfigPath: opts.project,
    tsconfigRaw: opts.tsconfigRaw,
    // A browser runs what is served, so JSX is compiled even if the tsconfig preserves it.
    _runnable: opts.serve || opts.appCommand === 'dev' || undefined,
    banner: opts.banner,
    footer: opts.footer,
    intro: opts.intro,
    outro: opts.outro,
    globalName: opts.globalName,
    globals: Object.keys(opts.globals).length > 0 ? opts.globals : undefined,
    publicPath: opts.publicPath,
    entryNames: opts.entryNames,
    chunkNames: opts.chunkNames,
    assetNames: opts.assetNames,
    assetInlineLimit: opts.assetInlineLimit,
    cssNames: opts.cssNames,
    jsx: opts.jsx,
    jsxDev: opts.jsxDev,
    jsxFactory: opts.jsxFactory,
    jsxFragment: opts.jsxFragment,
    jsxImportSource: opts.jsxImportSource,
    inject: opts.inject.map((p) => resolve(p)),
    devMode: opts.devMode,
    // web React Fast Refresh: native 빌드(options.zig:reactRefresh)에 전파 → 컴포넌트에
    // $RefreshReg$/accept emit. dev 블록이 기본 on(비-React 무해).
    reactRefresh: opts.reactRefresh,
    globalIdentifiers: opts.globalIdentifiers,
    // --polyfill / --run-before-main / --watch-folder 는 경로 → abs 변환 (--inject 와 동일).
    // --watch-include / --watch-exclude 는 루트 기준 glob 이므로 변환 안 함.
    polyfills: opts.polyfills?.length ? opts.polyfills.map((p) => resolve(p)) : undefined,
    runBeforeMain: opts.runBeforeMain?.length
      ? opts.runBeforeMain.map((p) => resolve(p))
      : undefined,
    watchDelay: opts.watchDelay,
    watchFolders: opts.watchFolders?.length ? opts.watchFolders.map((p) => resolve(p)) : undefined,
    watchInclude: opts.watchInclude?.length ? opts.watchInclude : undefined,
    watchExclude: opts.watchExclude?.length ? opts.watchExclude : undefined,
    jobs: opts.jobs,
    outbase: opts.outbase,
    plugins: dispatchPlugins.length > 0 ? dispatchPlugins : undefined,
    // compiler.styledComponents / compiler.emotion 도 bundle 모드에서 forward.
    // 누락 시 `zntc.config.json` 의 `compiler` 설정이 silently drop 돼 1st-party transform
    // (autoLabel 등) 이 활성화 안 됨.
    compiler: config?.compiler,
    // PR-plumb (#3318): zntc.config 의 `mf`(Module Federation) 를 NAPI 로
    // forward. 누락 시 `mf` 가 silently drop → 발행 패키지에서 MF 미동작
    // (native CLI 만 zntc.config.json mf 를 직접 읽어 동작했던 갭).
    mf: config?.mf,
  };
  // What a config says and nothing above has decided arrives as it is, so no option is lost silently.
  const { plugins: _, ...rest } = config ?? {};
  for (const [name, value] of Object.entries(rest)) options[name] ??= value;
  return options;
}

async function runBundle(opts, config, inspect = (result) => result) {
  const buildOpts = await buildBundleOptions(opts, config);
  // 디스크 기록은 **JS 한 곳**(아래 writeOutputArtifacts)에서만 한다. 네이티브 기본값이
  // `write: true` 라 그대로 두면 아래의 "발행 차단 에러면 산출물 보류" 게이트를 건너뛰고
  // 네이티브가 먼저 파일을 써 버린다(stdout 경로는 보류, --outfile 만 기록되는 불일치).
  buildOpts.write = false;
  // 배열형 alias 는 onResolve plugin 으로 구현돼 있고, 치환 결과를 native resolver 로 다시
  // 해석해야 확장자·index 가 붙는다. 그 `this.resolve` 는 **async build() 에서만** 주입되므로
  // (`NapiSyncPlugin.callHookFull` 의 의도된 제약) 배열 alias 가 있으면 async 경로로 보낸다.
  const needsAsync =
    (Array.isArray(buildOpts.plugins) && buildOpts.plugins.length > 0) ||
    Array.isArray(buildOpts.alias);
  const result = needsAsync ? await build(buildOpts) : buildSync(buildOpts);
  return publishBundleResult(opts, inspect(result));
}

function publishBundleResult(opts, result) {
  printResultDiagnostics(result, opts.logLevel, opts.logLimit);

  // 출력 — 파일/stdout 양쪽 **같은 게이트**. 번들이 내부적으로 앞뒤가 안 맞을 때만
  // (export 충돌·모호·누락) 산출물을 내지 않는다. 해석 불가 import 는 막지 않는다.
  // exit code 는 이와 별개로 에러가 있으면 1 이다 (dispatchBuild → main).
  // Native decides before log filtering. Keep compatibility with older bindings.
  const blocked =
    result.hasBlockingErrors ?? result.errors.some((e) => e.code !== 'unresolved_import');
  const toDisk = opts.outfile || opts.outdir;
  if (!blocked) {
    if (
      !toDisk &&
      result.outputFiles.slice(1).some((file) => file.path !== result.outputFiles[0].path + '.map')
    ) {
      throw new Error(
        'additional output files require an output path (-o or --outdir), stdout can only carry one file',
      );
    }
    const metadata =
      opts.metafile && result.metafile && !opts.analyze
        ? { path: opts.metafile, contents: Buffer.from(result.metafile) }
        : undefined;
    if (toDisk || metadata) {
      writeOutputArtifacts(
        toDisk ? result.outputFiles : [],
        opts,
        result.outputFiles[0]?.path,
        buildInputs(result),
        metadata,
      );
    }
    if (!toDisk && !opts.watchJson && result.outputFiles.length)
      process.stdout.write(result.outputFiles[0].text);
  }
  if (opts.metafile && result.metafile && opts.analyze) console.error(result.metafile);
  printProfile(opts);
  return result;
}

function printProfile(opts) {
  if (opts.profile.length > 0) process.stderr.write(profileReport(opts.profileFormat ?? 'table'));
}

/** The files of a page are written natively. The metafile is asked for by its own path. */
function reportMetafile(opts, result) {
  if (!opts.metafile || !result.metafile) return;
  if (opts.analyze) {
    console.error(result.metafile);
    return;
  }
  const metadata = { path: opts.metafile, contents: Buffer.from(result.metafile) };
  writeOutputArtifacts(
    [],
    { entryPoints: [], allowOverwrite: opts.allowOverwrite },
    '',
    [],
    metadata,
  );
}

function applySingleFileDynamicImportDefault(opts) {
  if (opts.splitting || opts.preserveModules) return;
  if (opts.inlineDynamicImports === false) {
    throw new Error(
      'inlineDynamicImports=false requires splitting or preserveModules in bundle mode',
    );
  }
  // Zig CLI 와 동일한 기본값: 단일 파일 번들은 dynamic import target 을 같은 파일에
  // 인라인해야 Hermes/Node 가 외부 chunk 없는 native import() 를 실행하지 않는다.
  opts.inlineDynamicImports = true;
}

// ─── Watch 모드 ───

// Use the same native graph, invalidation rules and subscriptions as the API.
// Return exactly the writes that made it past preflight, even on partial failure.
async function watchBundle(opts, config, onInitial) {
  const buildOpts = await buildBundleOptions(opts, config);
  let initial = true;
  return watch({
    ...buildOpts,
    _cliResult(result) {
      const written = [];
      let retry = true;
      const start = performance.now();
      try {
        if (!result?.outputFiles) throw new Error(result?.error ?? 'watch build failed');
        const publishOpts = buildOpts.watchFolders?.length
          ? { ...opts, _onWrite: (dest) => written.push(safeRealpath(dest)) }
          : opts;
        publishBundleResult(publishOpts, result);
        retry = !!result.hasBlockingErrors;
        if (!retry) opts.clean = false;
        const ms = result.elapsedMs + Math.round(performance.now() - start);
        if (opts.watchJson) {
          const event = result.errors.length
            ? { type: 'rebuild', success: false, error: formatErrors(result.errors) }
            : { type: 'rebuild', success: true, files: result.outputFiles.length, ms };
          console.log(JSON.stringify(event));
        } else if (!result.errors.length && opts.logLevel !== 'silent' && !opts.serve) {
          console.error('[watch] rebuilt in ' + ms + 'ms');
        }
      } catch (err) {
        if (opts.watchJson) {
          console.log(JSON.stringify({ type: 'rebuild', success: false, error: String(err) }));
        } else if (opts.logLevel !== 'silent') {
          console.error('[watch] error: ' + err);
        }
      } finally {
        if (initial) {
          initial = false;
          onInitial();
        }
      }
      return { written, retry };
    },
  });
}

/** The overlay only reaches an open page. */
function printWatchErrors(event, logLevel) {
  const errors = eventErrors(event ?? {});
  printResultDiagnostics({ errors, warnings: [] }, logLevel);
  return errors;
}

function skipWatchPath(filename) {
  return (
    !filename ||
    filename
      .split(sep)
      .some((part) => part === 'node_modules' || part === '.git' || part.startsWith('.zntc-'))
  );
}

async function runWatch(opts, config) {
  const handle = await watchBundle(opts, config, () => {
    if (opts.watchJson) console.log(JSON.stringify({ type: 'ready' }));
    else if (opts.logLevel !== 'silent') console.error('[watch] watching for changes...');
  });

  watchRestartInputs(opts, () => handle.stop());
}

// Capture each lookup before reading it, including higher-priority candidates
// which do not exist yet. Watch the same paths we protect from output writes.
function collectConfigInputs(opts) {
  const inputs = new Map();
  const watching = opts.watch || (opts.serve && opts.bundle);
  opts._configInputs = [];
  opts._restartInputs = inputs;
  function add(path) {
    if (inputs.has(path) || (!watching && !existsSync(path))) return false;
    inputs.set(path, watching ? inputVersion(path) : null);
    opts._configInputs.push(path);
    return true;
  }
  function onInput(name) {
    const path = resolve(name);
    // A module the config imports is as much an input as the config itself.
    if (add(path) && existsSync(path)) moduleInputs(path).forEach(add);
  }
  for (const name of opts.pluginPaths) onInput(name);
  return onInput;
}

// A directory watcher loses a missing or atomically replaced parent and
// matches unrelated basenames. Poll only the small set of JS loader inputs.
function inputVersion(path) {
  try {
    const st = statSync(path, { bigint: true, throwIfNoEntry: false });
    return st ? [st.dev, st.ino, st.size, st.mtimeNs, st.ctimeNs].join('/') : null;
  } catch (err) {
    return err.code === 'ENOTDIR' ? null : err.code;
  }
}

function watchRestartInputs(opts, close) {
  const timer = setInterval(() => {
    if (restarting) return;
    for (const [path, version] of opts._restartInputs) {
      if (inputVersion(path) === version) continue;
      void emitRestartAfter(opts, 'config 또는 .env 파일 변경 감지', async () => {
        await close();
        clearInterval(timer);
      });
      return;
    }
  }, 150);
}

/**
 * fs.watch 의 'error' 이벤트는 unhandled 면 process crash 를 일으킨다. macOS Node v24
 * 의 `recursive: true` 는 빈 디렉토리에서도 즉시 EMFILE 'error' 를 던질 수 있어
 * (kqueue 기반 한계), watch 가 죽는 건 허용하되 dev server 자체는 살아있도록 한다
 * — fail-soft. 첫 error 후 watcher 를 닫으므로 `once` 로 충분.
 */
function attachWatcherErrorHandler(watcher, dir, logLevel) {
  watcher.once('error', (err) => {
    reportWatcherError(dir, err, logLevel);
    try {
      watcher.close();
    } catch {}
  });
}

function reportWatcherError(dir, err, logLevel) {
  if (logLevel === 'silent') return;
  if (err && (err.code === 'EMFILE' || err.code === 'ENOSPC')) {
    console.error(
      `[watch] ${dir} 파일 감시 비활성화 (${err.code}): 변경 시 재빌드가 동작하지 않습니다. ` +
        `open-file 한도를 늘리거나 큰 하위 트리를 제거하세요.`,
    );
  } else {
    console.error(`[watch] ${dir} 감시 오류: ${err?.message ?? err}`);
  }
}

// One edit may yield multiple OS events. Once a child owns the restart,
// subsequent changes belong to its new watch session.
let restarting = false;
async function emitRestartAfter(opts, reason, beforeSpawn) {
  if (restarting) return;
  restarting = true;
  if (opts.watchJson) {
    console.log(JSON.stringify({ type: 'restart', reason }));
  } else if (opts.logLevel !== 'silent') {
    console.error(`[watch] ${reason} — restarting CLI...`);
  }
  try {
    await beforeSpawn();
  } catch (err) {
    restarting = false;
    console.error('[watch] failed to close before restart:', err);
    return;
  }
  const args = [...process.execArgv, ...process.argv.slice(1)];
  if (typeof process.execve === 'function' && process.platform !== 'win32') {
    process.execve(process.execPath, [process.execPath, ...args], {
      ...process.env,
      __ZNTC_WATCH_RESTART: 'exec',
    });
    return;
  }

  // On runtimes without execve keep a single supervisor. Children ask it to
  // replace them only after their own native watcher and server have stopped.
  if (supervised) {
    process.send('restart', () => process.exit(0));
    return;
  }
  const { spawn } = await import('node:child_process');
  let child;
  let stopping = false;
  for (const signal of ['SIGINT', 'SIGTERM']) {
    process.on(signal, () => {
      stopping = true;
      child.kill(signal);
    });
  }
  function start() {
    let restart = false;
    child = spawn(process.execPath, args, {
      stdio: ['inherit', 'inherit', 'inherit', 'ipc'],
      env: { ...process.env, __ZNTC_WATCH_RESTART: 'child' },
    });
    child.on('message', (message) => {
      restart = message === 'restart';
    });
    child.once('exit', (code) => {
      if (restart && !stopping && code === 0) start();
      else process.exit(code ?? 0);
    });
    child.once('error', (err) => {
      console.error(`[watch] restart failed: ${err}`);
      process.exit(1);
    });
  }
  start();
}

// ─── Serve 모드 ───

/**
 * #3858 — raw root .css 의 diff 기반 reconcile. 이전 scan 결과와 비교해
 * **사라진 path** 만 outdir 에서 unlink. 이전 design (raw vs outdir set diff)
 * 은 outdir 의 bundler/sass/css-modules 가 emit 한 transient file (chunk.css,
 * Button.module.zntc.css 등) 을 stale 오판 → unlink 회귀 (/code-review max #4/#5).
 *
 * caller 가 closure 로 prevRawSet 보관 — 매 cycle current scan + diff:
 *   - removed = prev ∖ current → outdir 의 동일 rel path unlink
 *   - prev := current
 *
 * .scss/.sass 는 sass pipeline 이 별도 outdir 에 emit, raw root 의 .scss 자체
 * 삭제 시 sass 산출물도 dev_controller 가 cleanup. reconcile 은 plain raw .css
 * 만 cover (사용자가 직접 만든 .css 파일).
 *
 * cost: O(raw .css count) walk per rebuild — 일반적 small (dozens).
 */
function createReconcileOutdirCss(rawRoot, outdir) {
  let prevRawSet = new Set();

  function scanRawCss() {
    const set = new Set();
    function walk(dir, relBase) {
      let entries;
      try {
        entries = readdirSync(dir, { withFileTypes: true });
      } catch {
        return;
      }
      for (const e of entries) {
        if (e.name === 'node_modules' || e.name === '.git') continue;
        if (e.name.startsWith('.zntc-')) continue;
        const rel = relBase ? `${relBase}/${e.name}` : e.name;
        if (e.isDirectory()) walk(join(dir, e.name), rel);
        else if (e.isFile() && e.name.endsWith('.css')) set.add(rel);
      }
    }
    walk(rawRoot, '');
    return set;
  }

  // 첫 호출 시 prev 를 현재 raw scan 으로 초기화 — 첫 reconcile cycle 에서
  // 모든 outdir .css 가 stale 로 오판되는 것 회피.
  prevRawSet = scanRawCss();

  return function reconcile() {
    const current = scanRawCss();
    for (const rel of prevRawSet) {
      if (current.has(rel)) continue;
      const target = join(outdir, rel);
      try {
        unlinkSync(target);
      } catch {
        // best-effort — file 이 없거나 race
      }
    }
    prevRawSet = current;
  };
}

async function runServe(opts, config, { appDev = null } = {}) {
  const isBun = typeof globalThis.Bun !== 'undefined';
  // appDev 모드에서만 web 모듈 (HMR_MSG / APP_DEV_HMR_*_PATH / createHmrChannel /
  // APP_DEV_HMR_CLIENT) 이 필요. handleRequest / watch drain 의 hot path 마다
  // `web.X.Y` property chain 을 재계산하지 않도록 진입 시점에 destructure 해
  // 캐시 (per-request 호출, #2539 PR #6a /simplify finding).
  const web = appDev ? await loadWebModule() : null;
  const hmr = web ? web.createHmrChannel() : null;
  const HMR_MSG = web?.HMR_MSG;
  const APP_DEV_HMR_CLIENT = web?.APP_DEV_HMR_CLIENT;
  const APP_DEV_HMR_CLIENT_PATH = web?.APP_DEV_HMR_CLIENT_PATH;
  const APP_DEV_HMR_WS_PATH = web?.APP_DEV_HMR_WS_PATH;
  const APP_DEV_REACT_REFRESH_PATH = web?.APP_DEV_REACT_REFRESH_PATH;
  // React Fast Refresh preamble (react-refresh 런타임 글로벌 노출 + injectIntoGlobalHook).
  // reactRefresh on + react 설치 시에만 non-null(=비-React 앱은 주입/서빙/경고 0). lazy 1회 캐시.
  const reactRefreshAppRoot = opts.appRoot ? resolve(opts.appRoot) : process.cwd();
  let reactRefreshPreamble; // undefined=미계산, null=스킵, string=서빙
  const getReactRefreshPreamble = () => {
    if (reactRefreshPreamble === undefined) {
      reactRefreshPreamble =
        web && opts.reactRefresh ? web.buildReactRefreshPreamble(reactRefreshAppRoot) : null;
    }
    return reactRefreshPreamble;
  };
  let serverHandle = null;
  const upgradedSockets = new Set();
  // Both serving modes must stop the previous writer before restarting.
  let nativeWatchHandle = null;
  // #4062 — JS dev 서버 lazy on-demand 라우트. 게이트 = `--lazy` CLI 플래그(PR-C-3) 또는
  // env `ZNTC_LAZY=1`(동치 fallback). D105 접근1: native lazy 프리미티브(#4069/#4070, watch
  // lazySeeds + build lazyForceParse) 위에 JS 서버가 얇게 on-demand 라우팅을 얹는다. lazy 동적
  // 청크는 emit-skip 되므로(디스크에 없음) 브라우저가 `/<stem>-<8hex>.js` 를 요청하면 그 seed 만
  // force-parse 한 단발 build() 로 즉석 생성·캐시해서 서빙한다. 게이트 OFF 면 아래 전부 무시 → 0 영향.
  const lazyMode = opts.lazy === true || process.env.ZNTC_LAZY === '1';
  // pathHash(8 hex) → seed 절대경로. watch onReady/onRebuild 의 event.lazySeeds 로 갱신.
  const lazySeedMap = new Map();
  // pathHash → { body, type }. on-demand 빌드 결과 캐시. rebuild 마다 무효화(seed 본문 변경 가능).
  const lazyChunkCache = new Map();
  // Stylesheets that came with those chunks, by file name. The watcher writes them
  // to disk a moment later; until then the chunk would link a missing file.
  const lazyStyles = new Map();
  // pathHash → in-flight build Promise. 같은 청크 동시 요청을 coalesce(중복 build 회피).
  const lazyInflight = new Map();
  // on-demand build() 직렬화 tail. 페이지 로드 시 여러 lazy 청크가 동시 요청돼도 native build()
  // 를 한 번에 하나씩만 돌려 watch worker 와의 동시 재진입 위험을 없앤다(/code-review Q2).
  let lazyBuildTail = Promise.resolve();
  // #4062 PR-C-2 — 캐시 세대(epoch). rebuild(captureLazyState)가 캐시를 무효화할 때마다 +1.
  // on-demand build 가 시작 시 epoch 를 캡처하고 완료 후 비교해, 빌드 도중 rebuild 가 끼면
  // (epoch 변동) 그 결과를 캐시에 넣지 않는다(옛 소스로 만든 stale 바이트가 비워진 캐시를
  // 재오염하는 것을 막음 — native LazyState.epoch PR-4-iii 패턴 이식).
  let lazyEpoch = 0;
  // lazy entry 청크의 디스크 경로(`<entrystem>.js`). served index.html 은 prepareDev 가 non-split
  // 으로 `/bundle.js` 를 참조하게 rewrite 했지만, watch lazy 빌드의 entry 청크는 stem 이름이라
  // mismatch → `/bundle.js` 를 이 파일로 alias.
  // 페이지의 모듈 스크립트마다 하나씩이며 차례로 이어 보낸다.
  let lazyEntryFiles = [];
  // on-demand 단발 build() 옵션 템플릿(watchBuildOpts 와 동일 lazy 설정, callback/outdir 제거).
  let lazyOnDemandOpts = null;
  const mimeTypes = {
    '.html': 'text/html',
    '.js': 'application/javascript',
    '.mjs': 'application/javascript',
    '.css': 'text/css',
    '.json': 'application/json',
    '.png': 'image/png',
    '.jpg': 'image/jpeg',
    '.gif': 'image/gif',
    '.svg': 'image/svg+xml',
    '.ico': 'image/x-icon',
    '.woff': 'font/woff',
    '.woff2': 'font/woff2',
    '.map': 'application/json',
  };

  // #3796/#3798 root-cause — cold-start 시 runBundle 호출 제거. native watch 가 initial
  // 빌드 + outdir 출력 + appDev hooks 전부 담당. plugin.setup() 1회만 invoke (cold-start
  // 시점). race 회피는 HTTP server listen 을 watch.onReady 까지 wait — `napi_tsfn_blocking`
  // 모드라 worker 가 outdir 출력 완료 후 ready_event firing, JS callback 안에서 markWatchReady.
  if (opts.bundle && opts.entryPoints.length > 0) {
    opts.outdir = opts.outdir || join(opts.serveDir, '.zntc-serve');
    if (!opts.watch) {
      opts.watch = true;
    }
  }

  // Both app dev and plain bundle serving publish before accepting requests.
  const watchBundleOnServe = opts.bundle && opts.watch && opts.entryPoints.length > 0;
  // Settled by the first result of the current watch session. An app whose HTML
  // names another entry starts a new session, which is awaited the same way.
  const watchReadyResolvers = [];
  const expectWatchReady = () => new Promise((r) => watchReadyResolvers.push(r));
  const watchReadyPromise = expectWatchReady();
  const markWatchReady = () => {
    for (const ready of watchReadyResolvers.splice(0)) ready();
  };
  if (!watchBundleOnServe) markWatchReady();
  let watchAppEntry = null;
  // Runs the style pipeline again once the app is being served.
  let refreshStyles = null;
  // Takes the files that the native watcher found changed.
  let noteChanges = null;
  // The bundler reached stylesheets outside the app that have to be prepared first.
  const adoptStyles = (event) => {
    const errors = event?.errors ?? [];
    const unloadable = errors.filter((e) => e.code === 'no_loader').map((e) => e.file);
    const isComplete = event?.success !== false && errors.length === 0;
    return appDev.adoptStyles(event?.cssModules ?? [], unloadable, isComplete);
  };
  // Set while the full style pipeline runs and rebuilds the bundle itself.
  let fullRebuild = false;

  const serveDir = resolve(opts.outdir || opts.serveDir);
  const baseUrl = appDev?.base ?? normalizeAppBase(opts.base ?? '/');
  const base = decodePath(baseUrl) ?? baseUrl;
  function stripBase(pathname) {
    if (!base || base === '/') return pathname;
    if (pathname === base.slice(0, -1)) return '/';
    return pathname.startsWith(base) ? pathname.slice(base.length - 1) : pathname;
  }

  // #3799 — HMR Update modules 의 sourceMappingURL 이 가리키는 lazy sourcemap endpoint.
  // dev_overlay_client.js 의 __zntc_apply_update 가 eval 한 module code 끝의 주석을 DevTools
  // 가 fetch 함. RN bridge 의 `/__zntc_hmr_map/<id>` 와 동일 path.
  const HMR_MAP_PATH = '/__zntc_hmr_map/';

  // `sentPath` is the same path as it was sent. An id in it keeps its separators.
  function handleRequest(pathname, sentPath, accept) {
    if (appDev && pathname === APP_DEV_HMR_CLIENT_PATH) {
      return {
        status: 200,
        body: APP_DEV_HMR_CLIENT,
        type: 'application/javascript',
      };
    }
    // React Fast Refresh preamble — 앱 번들보다 먼저 실행되는 classic <script> 본문.
    if (appDev && opts.reactRefresh && pathname === APP_DEV_REACT_REFRESH_PATH) {
      const body = getReactRefreshPreamble();
      if (body != null) return { status: 200, body, type: 'application/javascript' };
    }
    // #3799 — HMR module 별 sourcemap. nativeWatchHandle 이 lazy cache 한 V3 JSON 을
    // moduleId 로 조회. handle 가 stop 됐거나 module 미수집 시 null → 404. 사용자
    // app 의 routing 우선순위 (base prefix 처리) 보다 앞에 위치 — `__zntc_hmr_map/`
    // 는 internal prefix 라 base 영향 무관.
    if (appDev && sentPath.startsWith(HMR_MAP_PATH) && nativeWatchHandle) {
      try {
        const moduleId = decodeURIComponent(sentPath.slice(HMR_MAP_PATH.length));
        const sm = nativeWatchHandle.getHmrSourceMap(moduleId);
        if (sm) {
          return { status: 200, body: sm, type: 'application/json' };
        }
      } catch {
        // handle stop, unwrap 실패, 잘못된 인코딩 — 404
      }
      return { status: 404, body: 'Not Found', type: 'text/plain' };
    }
    pathname = stripBase(pathname);
    if (pathname === '/') pathname = '/index.html';
    // The watcher keeps the map of the current bundle in memory.
    if (appDev && nativeWatchHandle && pathname === '/bundle.js.map') {
      const map = nativeWatchHandle.getBundleSourceMap();
      if (map) return { status: 200, body: map, type: 'application/json' };
    }

    const forbidden = { status: 403, body: PRIVATE_FILE, type: 'text/plain' };
    if (isPrivatePath(pathname)) return forbidden;
    let filePath = join(serveDir, pathname);
    // A directory has no contents to send, so its address is an application route.
    if (!isExistingFile(filePath)) {
      const fallback = normalizeSpaFallback(opts.spaFallback);
      if (!fallback || !requestAcceptsHtml(accept) || looksLikeAssetPath(pathname)) {
        return { status: 404, body: 'Not Found', type: 'text/plain' };
      }
      const fallbackPath = resolve(serveDir, fallback);
      const insideServeDir =
        fallbackPath === serveDir || fallbackPath.startsWith(`${serveDir}${sep}`);
      if (!insideServeDir || !isExistingFile(fallbackPath)) {
        return { status: 404, body: 'Not Found', type: 'text/plain' };
      }
      filePath = fallbackPath;
    }

    if (!isSharedFile(serveDir, filePath, pathname, isPrivatePath)) return forbidden;
    const ext = extname(filePath);
    const type = mimeTypes[ext] || 'application/octet-stream';
    const body = readFileSync(filePath);
    return { status: 200, body, type };
  }

  // #4062 PR-B-2 — lazy 상태 갱신. watch onReady/onRebuild event 의 lazySeeds 로 pathHash→seed
  // 맵을 다시 채우고, entry 청크 파일을 식별하고, 캐시를 무효화한다(seed 본문 변경 가능).
  // event.outputs 는 디스크 경로 목록. entry 청크 = entry stem(`<name>.js`)과 basename 이 일치하는
  // 출력(splitting 의 entry 청크 네이밍). dev 모드는 content-hash off 라 stem 그대로.
  function captureLazyState(event) {
    // 실패한 rebuild(event.success===false)는 무시 — 직전 성공 빌드의 seed/cache 를 유지한다
    // (clear 하면 다음 요청이 또 실패할 빌드를 돌려 last-good 청크를 잃는다). onReady event 는
    // success 필드가 없어(undefined) 통과한다.
    if (!lazyMode || !event || event.success === false) return;
    // 정밀 캐시 무효화(#4062 후속) — 매 rebuild 전체 clear 하면 무관한 편집에도 멀쩡한 lazy
    // 청크가 버려져 다음 요청이 cold build()(store 없는 단발이라 ~수초)를 돈다. 대신 변경 파일
    // (event.changed, 절대경로)이 *닿은* 청크만 버린다 — 캐시 항목의 moduleIds(청크 내 모듈
    // 절대경로)와 교집합이 있을 때만. graph 모양이 바뀐 rebuild(graphChanged=모듈 추가/제거)는
    // moduleIds 가 stale 일 수 있어(신규 파일이 옛 moduleIds 에 없음) 전체 clear 로 fallback.
    // changed 가 없으면(onReady 등) 보수적으로 전체 clear.
    const changedAbs =
      Array.isArray(event.changed) && event.changed.length > 0
        ? new Set(event.changed.map((p) => resolve(p)))
        : null;
    if (event.graphChanged || !changedAbs) {
      lazyChunkCache.clear();
    } else {
      for (const [hash, entry] of lazyChunkCache) {
        const ids = entry.moduleIds;
        // moduleIds 미보유(방어) 또는 변경 파일과 교집합 → 버림.
        if (!Array.isArray(ids) || ids.some((id) => changedAbs.has(resolve(id)))) {
          lazyChunkCache.delete(hash);
        }
      }
    }
    // epoch 증가는 항상 — 진행 중 on-demand build 가 이 무효화를 넘겨 stale 바이트를 재캐시하지
    // 못하게(in-flight race backstop). 정밀 delete 와 직교(어떤 항목을 버리든 race 가드는 유지).
    lazyEpoch++;
    // seed 맵은 event.lazySeeds 가 *실제로 올 때만* 교체한다. 일반 편집(동적 import 를 가진
    // 모듈이 cache-hit)은 native 가 graph.lazy_seeds 를 다시 안 쌓아 lazySeeds 가 undefined 로
    // 온다 — 무조건 clear 하면 직전 유효 맵을 날려(PR-B-2 보다 나쁨) on-demand 라우트가 죽는다.
    // 새 seed 집합(동적 import 추가/제거 = importer 재파싱)일 때만 clear+repopulate.
    // (lazyEntryFiles 가 직전 값을 지키는 것과 같은 원리.)
    if (Array.isArray(event.lazySeeds)) {
      lazySeedMap.clear();
      for (const s of event.lazySeeds) {
        if (s && typeof s.pathHash === 'string' && typeof s.path === 'string') {
          lazySeedMap.set(s.pathHash, s.path);
        }
      }
    }
    // event.outputs 는 outdir 기준 bare 파일명("main.js") — serveDir 로 절대화한다(이미 절대면 그대로).
    const outputs = (Array.isArray(event.outputs) ? event.outputs : [])
      .filter((p) => typeof p === 'string')
      .map((p) => resolve(serveDir, p));
    const stem = (p) => p.slice(0, p.length - extname(p).length).replaceAll('\\', '/');
    const files = opts.entryPoints.map((entry) => {
      const source = stem(resolve(entry));
      // `a/main.js` 와 `b/main.js` 처럼 이름이 같으면 폴더까지 맞는 쪽이다.
      const shared = (p) => {
        const name = '/' + stem(relative(serveDir, p));
        return source.endsWith(name) ? name.length : 0;
      };
      return outputs
        .filter((p) => p.endsWith('.js') && basename(p, '.js') === basename(source))
        .sort((a, b) => shared(b) - shared(a))[0];
    });
    // fallback: entry stem 매칭 실패 시 `__zntc_load_chunk` 를 포함한 .js 출력(동적 import 보유 청크).
    if (!files[0]) {
      for (const p of outputs) {
        if (!p.endsWith('.js')) continue;
        try {
          if (readFileSync(p, 'utf8').includes('__zntc_load_chunk(')) {
            files[0] = p;
            break;
          }
        } catch {
          // 읽기 실패 — skip
        }
      }
    }
    // dev rebuild 는 skip_bundle_output 라 event.outputs 가 비어있을 수 있다(#3796). entry 를
    // 못 찾았으면 직전 값을 유지(entry 청크 파일명은 stem 고정이라 안정 — 매 요청 readFileSync 라
    // 내용은 자동 fresh). 찾았을 때만 갱신.
    lazyEntryFiles = files.map((path, i) => path ?? lazyEntryFiles[i]);
  }

  // #4062 PR-B-2 — lazy on-demand 라우트. 반환 null = lazy 라우트가 처리 안 함(기존 handleRequest 로).
  //   ① `/bundle.js` (served index.html 이 참조) → lazy entry 청크 alias.
  //   ② `/<stem>-<8hex>.js` → seed 역참조 후 그 seed 만 force-parse 한 단발 build() 로 동적 청크 생성.
  async function tryServeLazy(pathname) {
    if (!lazyMode) return null;
    pathname = stripBase(pathname);
    // ① entry alias — served index.html 의 `/bundle.js` 를 lazy entry 청크로.
    if ((pathname === '/bundle.js' || pathname === '/index.js') && lazyEntryFiles[0]) {
      try {
        return {
          status: 200,
          body: [...new Set(lazyEntryFiles.filter(Boolean))]
            .map((path) => readFileSync(path, 'utf8'))
            .join('\n'),
          type: 'application/javascript',
        };
      } catch {
        return null; // 파일 사라짐 — 정적 fallback
      }
    }
    const style = lazyStyles.get(pathname.slice(1));
    if (style && !existsSync(join(serveDir, pathname))) {
      return { status: 200, body: style, type: 'text/css' };
    }
    // ② on-demand 동적 청크.
    const m = pathname.match(/-([0-9a-f]{8})\.js$/);
    if (!m) return null;
    const pathHash = m[1];
    const seedPath = lazySeedMap.get(pathHash);
    if (!seedPath) return null; // 알 수 없는 hash — 정적 자산일 수 있어 fallback
    // #4079 PR-3 (dev materialize) — 이 seed 가 방문됐으니 watch worker 가 그것을 force-parse 해
    // 정식 청크로 emit(이후 정적 서빙) + transitive deps 를 감시(깊은 편집 HMR + warm 재빌드)하게
    // 한다. native 가 dedup 하므로 매 요청 호출 무해. PR-1 의 path-hash 안정 이름 덕에 on-demand
    // 청크 URL ↔ watch emit 청크 URL 이 동일해 전환이 매끄럽다. 아래 on-demand build 는 첫 요청
    // 즉시성용(watch rebuild 는 ≤200ms 비동기). 구 native 바이너리면 메서드 부재 → 옵셔널 no-op.
    nativeWatchHandle?.requestLazySeed?.(seedPath);
    const cached = lazyChunkCache.get(pathHash);
    if (cached) return cached;
    if (!lazyOnDemandOpts) return null;
    // 같은 청크 동시 요청은 진행 중 build 를 공유(coalesce).
    const existing = lazyInflight.get(pathHash);
    if (existing) return existing;
    // tail 에 체인 → on-demand build 들을 직렬화(동시 native build()+watch worker 재진입 회피).
    const job = lazyBuildTail.then(async () => {
      // 큐 대기 중 cache 가 채워졌으면(다른 동일 요청이 먼저 완료) 그대로 재사용.
      const c = lazyChunkCache.get(pathHash);
      if (c) return c;
      // build 시작 직전 세대 캡처 — 완료 후 변동(=빌드 도중 rebuild) 시 캐시 오염 방지.
      const epoch = lazyEpoch;
      try {
        const r = await build({ ...lazyOnDemandOpts, lazyForceParse: [seedPath] });
        if (r.errors && r.errors.length > 0) return null;
        // seed 모듈을 포함한 청크를 moduleIds 로 찾는다(force-parse 라 그 seed 가 어느 청크에 인라인됨).
        const chunk = (r.outputFiles ?? []).find(
          (f) => Array.isArray(f.moduleIds) && f.moduleIds.includes(seedPath),
        );
        if (!chunk) return null;
        for (const file of r.outputFiles) {
          if (file.path.endsWith('.css')) lazyStyles.set(basename(file.path), file.contents);
        }
        const result = {
          status: 200,
          body: chunk.contents,
          type: 'application/javascript',
          // 정밀 무효화용 — 이 청크에 들어간 모듈 절대경로 집합. rebuild 시 event.changed 와
          // 교집합이 있을 때만 이 항목을 버린다(무관한 편집엔 보존 → cold 재빌드 회피).
          moduleIds: Array.isArray(chunk.moduleIds) ? chunk.moduleIds : [],
        };
        // 빌드 도중 rebuild 가 끼지 않았을 때만 캐시(epoch 불변). 끼었으면 이 결과는 옛 소스
        // 기반이라 캐시하지 않고(다음 요청이 fresh 재빌드) 이번 응답으로만 반환.
        if (lazyEpoch === epoch) lazyChunkCache.set(pathHash, result);
        return result;
      } catch (err) {
        console.error('[serve] lazy chunk build failed:', err);
        return null;
      }
    });
    lazyBuildTail = job.catch(() => {}); // tail 은 reject 흡수(다음 build 가 멈추지 않게).
    lazyInflight.set(pathHash, job);
    try {
      return await job;
    } finally {
      lazyInflight.delete(pathHash);
    }
  }

  const useTls = opts.certfile && opts.keyfile;
  const names = { own: opts.host, extra: opts.allowedHosts };

  const proxies = Object.entries(opts.proxy).map(([prefix, target]) => {
    return { prefix: decodePath(prefix) ?? prefix, target };
  });
  // Where to forward a request. Undefined without a rule for it, null when it would go to
  // another server. A backend may understand a path that is malformed here.
  function forwardAddress(url) {
    const pathname = decodePath(url.pathname) ?? url.pathname;
    const rule = proxies.find(({ prefix }) => pathname.startsWith(prefix));
    return rule && proxyUrl(rule.target, restAfter(url.pathname, rule.prefix) + url.search);
  }

  // Same answers on Node and Bun. Proxied requests and sockets do not come here.
  async function answer(url, header) {
    const pathname = decodePath(url.pathname);
    const { status, body, type } =
      pathname === null
        ? { status: 400, body: 'Bad Request', type: 'text/plain' }
        : ((await tryServeLazy(pathname)) ??
          handleRequest(pathname, url.pathname, header('accept') ?? ''));
    return { status, body, headers: { 'Content-Type': type, ...corsHeaders(header, names) } };
  }

  // #3796/#3798 root-cause — watch handle 을 HTTP listen 전에 띄움. cold-start runBundle 제거
  // 후 watch worker 가 outdir 출력 + appDev hooks 담당. HTTP listen 은 watchReadyPromise 까지
  // wait → server listen 시점에 outdir 채워진 상태 (race-free).
  if (watchBundleOnServe && !(appDev && hmr)) {
    nativeWatchHandle = await watchBundle(opts, config, markWatchReady);
  } else if (watchBundleOnServe) {
    // app dev path (appDev 활성) — caller-pre-warm 으로 prepare 가 처리한
    // css plugin 을 dispatcher 에서 제거 필요. bundle 모드 (appDev=null) 는
    // filter false (사용자 명시 css() 가 dispatcher 에 정상 전달).
    const watchBuildOpts = await buildBundleOptions(opts, config, {
      filterCallerPreWarmCss: true,
    });
    watchBuildOpts.devMode = true;
    // Serve a complete bundle after every edit. Native dev watch still
    // compares module codes for HMR. Delta-only consumers opt in separately.
    watchBuildOpts.collectModuleCodes = false;
    // #4062 PR-B-2 — lazy on-demand 활성화. lazy 동적 청크는 (a) code splitting 으로 분리되고
    // (b) IIFE registry(`__zntc_require`/`__zntc_load_chunk`) 로 로드되어야 한다. dev 단일파일
    // 기본(applySingleFileDynamicImportDefault 가 splitting 미설정 시 inlineDynamicImports=true)
    // 을 명시적으로 끄고 splitting+iife 를 강제한다. on-demand 단발 build() 템플릿도 동일 설정으로
    // 준비(watch callback/outdir 제거 — build() 는 outdir 없으면 in-memory outputFiles 반환).
    if (lazyMode) {
      watchBuildOpts.splitting = true;
      watchBuildOpts.inlineDynamicImports = false;
      watchBuildOpts.lazyCompilation = true;
      watchBuildOpts.format = 'iife';
      lazyOnDemandOpts = {
        ...watchBuildOpts,
        splitting: true,
        inlineDynamicImports: false,
        lazyCompilation: true,
        format: 'iife',
      };
      delete lazyOnDemandOpts.onReady;
      delete lazyOnDemandOpts.onRebuild;
      // outdir/outfile 둘 다 제거 → build() 가 write skip(in-memory outputFiles)해 watch 의
      // 디스크 출력을 매 요청마다 clobber 하지 않게 한다(/code-review: outfile 누락 footgun).
      delete lazyOnDemandOpts.outdir;
      delete lazyOnDemandOpts.outfile;
      delete lazyOnDemandOpts.watch;
    }
    // issue #3858 — appDev path 에서 watchFolders 자동 = app root. 사용자가 직접
    // .css 파일을 import 없이 만들었을 때 (graph 외) 신규 file 의 add 감지를
    // native watcher (TrackedFileSet 의 dir-watch) 가 처리하도록 root_dir 등록.
    // opts._appWatchRoot 는 runAppDev 가 stash 한 사용자 source code root (outdir
    // 아닌 진짜 src/ 컨테이너). 사용자 명시 watchFolders 가 있으면 union — 우선순위 유지.
    let reconcileOutdir = null;
    if (opts._appWatchRoot) {
      const autoWatchRoot = resolve(opts._appWatchRoot);
      const existing = Array.isArray(watchBuildOpts.watchFolders)
        ? watchBuildOpts.watchFolders
        : [];
      if (!existing.includes(autoWatchRoot)) {
        watchBuildOpts.watchFolders = [...existing, autoWatchRoot];
      }
      // issue #3858 — reconcileOutdir factory 생성 (closure 가 prev/current raw
      // .css set 추적). onRebuild 마다 호출 — sass/.module/.chunk emit 영향 0.
      if (opts.outdir) {
        reconcileOutdir = createReconcileOutdirCss(autoWatchRoot, resolve(opts.outdir));
      }
    }
    watchBuildOpts.onReady = async (event) => {
      try {
        if (adoptStyles(event)) {
          const prepared = await appDev.prepare([]);
          opts._protectedInputs = prepared.protectedInputs;
          opts._sourceCopy = prepared.sourceCopy;
          await watchAppEntry(prepared.entryPaths);
          return;
        }
        const errors = printWatchErrors(event, opts.logLevel);
        if (errors.length) hmr.reportError(errors);
        else hmr.clearError();
        if (event?.outputError || event?.hasBlockingErrors) {
          // The rebuild that repairs the bundle only links stylesheets. They have
          // to be in place already.
          await appDev.afterBundle();
          return;
        }
        captureLazyState(event); // #4062 — lazySeed 맵 + entry 청크 식별 (lazyMode 아니면 no-op)
        appDev.publishBundleCss(event?.outputs ?? [], event?.cssModules ?? []);
        await appDev.afterBundle();
      } catch (err) {
        web.blameOriginals(err);
        console.error('[serve] initial appDev hooks failed:', err);
        hmr.reportThrownError(err);
      } finally {
        markWatchReady();
      }
    };
    watchBuildOpts.onRebuild = (event) => {
      // A worker initialization error arrives here without an onReady event.
      if (event?.success === false) markWatchReady();
      noteChanges?.(event?.changed ?? []);
      if (refreshStyles && adoptStyles(event)) {
        refreshStyles();
        return;
      }
      printWatchErrors(event, opts.logLevel);
      void (async () => {
        try {
          // #4062 PR-C-1 — rebuild 마다 lazy 상태 갱신: seed 맵을 event.lazySeeds 로 다시 채우고
          // (신규 동적 import 추가/제거 반영) 청크 캐시를 무효화한다. captureLazyState 가 실패한
          // rebuild 는 skip, outputs 가 비면(skip_bundle_output) entry 는 유지한다. (PR-B-2 는
          // onRebuild 가 lazySeeds 미노출이라 cache.clear 만 했음 — PR-C-1 에서 native 가 노출.)
          captureLazyState(event);
          // issue #3858 — native onRebuild 의 cssChanges 분기는 PR #3859 머지로
          // 도입됐으나, drain (fs.watch) 가 이미 같은 fs event 받아 updateAppDevStyles
          // (syncDirty + afterBundle, PostCSS incremental) 로 처리. dual watch race
          // 의 source 였음 + prepare 호출이 PostCSS 를 tempRoot 전체 reprocess →
          // "processed N" 회귀 (dev-hmr/postcss test fail). drain 단일 처리로 통합.
          // graph 외 .css ADD case (#3858 핵심) 는 drain 의 fs.watch (recursive)
          // 가 신규 add event 받아 처리 — native 의 cssChanges 분기 redundant.
          // issue #3858 — 매 rebuild 마다 outdir reconcile (raw root .css diff
          // 후 사라진 path 만 outdir unlink). closure factory 의 prev/current
          // diff 로 outdir 의 sass/.module/.chunk emit 영향 0.
          if (event && event.success && reconcileOutdir) {
            reconcileOutdir();
          }
          // The full pipeline writes unprocessed styles first and publishes its own
          // result, so what the watcher sees in the meantime is not shown.
          let css = null;
          if (event?.success && !fullRebuild) {
            try {
              css = appDev.publishBundleCss(event.assets ?? [], event.cssModules ?? []);
            } catch (cssErr) {
              console.error('[serve] css update failed:', cssErr);
            }
          }
          // Before the result itself: a client that swaps a stylesheet also closes
          // the overlay, which must stay open for the errors reported below.
          if (css?.hrefs.length && !css.linksChanged && (!event.graphChanged || event.updates)) {
            for (const href of css.hrefs) {
              hmr.broadcast({ type: web.HMR_MSG.CssUpdate, href, timestamp: Date.now() });
            }
            if (opts.logLevel !== 'silent') console.error('[serve] css updated');
          }
          const annotated =
            event && event.success && event.updates && event.updates.length > 0
              ? {
                  ...event,
                  updates: event.updates.map((u) => ({
                    ...u,
                    code: `${u.code}\n//# sourceMappingURL=${HMR_MAP_PATH}${encodeURIComponent(u.id)}\n`,
                  })),
                }
              : event;
          // Importing the first stylesheet, or removing the last one, does not count
          // as a change of the module graph. An open page has no link to swap.
          const outcome = web.broadcastRebuildEvent(
            hmr,
            css?.linksChanged
              ? { ...annotated, graphChanged: true, updates: undefined }
              : annotated,
          );
          // #4079: lazy(splitting) dev 는 분할 청크가 dev HMR 모듈 레지스트리에 없어 module-level
          // HMR 이 불가하다(dev init lowering 이 production init 로 fallback). 그래서 lazy 청크
          // 안의 모듈을 편집하면 rebuild 는 변경을 감지(event.changed)하지만 module update 를
          // 못 만들어 broadcastRebuildEvent 가 'noop' 으로 끝나 화면이 안 갱신된다 → full reload 로 갈음.
          // 단 (a) 'update'(메인 번들 모듈 변경 — 진짜 HMR 적용 가능)와 'full-reload'(graphChanged)
          //  /'error' 는 제외, (b) CSS 변경은 drain 의 CSS-only HMR(live <link> swap)이 처리하므로
          //  *비-CSS* 변경이 하나라도 있을 때만 full reload(전부 CSS 면 CSS HMR 보존).
          // errors 가 있으면(partial build) overlay 가 latch 된 상태 — full reload 는 overlay 를
          // 숨기고 깨진 상태로 리로드하므로 skip(에러는 그대로 보여줌, 다음 성공 빌드가 갱신).
          if (lazyMode && event.success && outcome === 'noop' && !event.errors?.length) {
            const hasNonCss = (event.changed ?? []).some(
              (p) => !/\.(css|scss|sass|less|styl|pcss|postcss)$/i.test(p),
            );
            if (hasNonCss) hmr.broadcast({ type: web.HMR_MSG.FullReload, timestamp: Date.now() });
          }
        } catch (err) {
          console.error('[serve] hmr broadcast error:', err);
        }
      })();
    };
    let appWatchSession = null;
    const startAppWatch = () => {
      // A result queued before stop() can still arrive afterwards. It must not
      // pass for the first result of the session that replaced it.
      const session = (appWatchSession = Symbol('app watch'));
      const whileCurrent = (handler) => (event) =>
        session === appWatchSession ? handler(web.blameOriginals(event)) : undefined;
      try {
        nativeWatchHandle = watch({
          ...watchBuildOpts,
          onReady: whileCurrent(watchBuildOpts.onReady),
          onRebuild: whileCurrent(watchBuildOpts.onRebuild),
        });
      } catch (err) {
        console.error('[serve] native watch failed to start (incremental HMR disabled):', err);
        markWatchReady();
      }
    };
    startAppWatch();
    // Follow the entry named by the HTML without dropping connected browsers.
    // stop() waits for the worker, so it cannot write over the new bundle.
    watchAppEntry = async (entryPaths) => {
      nativeWatchHandle?.stop();
      nativeWatchHandle = null;
      opts.entryPoints = entryPaths;
      for (const options of [watchBuildOpts, lazyOnDemandOpts]) {
        if (!options) continue;
        options.entryPoints = entryPaths.map((path) => resolve(path));
        options._protectedInputs = opts._protectedInputs;
        options._sourceCopy = opts._sourceCopy;
      }
      const ready = expectWatchReady();
      startAppWatch();
      await ready;
    };
  }

  // The native callbacks are unref'ed. Keep Node alive during a slow first
  // build and clear the timer immediately when the initial result arrives.
  if (watchBundleOnServe) {
    const keepAlive = setInterval(() => {}, 60000);
    try {
      await watchReadyPromise;
    } finally {
      clearInterval(keepAlive);
    }
  }

  if (isBun) {
    // Bun.serve
    const serveOpts = {
      port: opts.port,
      hostname: opts.host,
      async fetch(req, server) {
        const header = (name) => req.headers.get(name);
        // Not an address when the host is not valid.
        const url = URL.parse(req.url);
        const isSocket = hmr !== null && decodePath(url?.pathname ?? '') === APP_DEV_HMR_WS_PATH;
        const refusal = refuseRequest(header, names, isSocket);
        if (refusal) return new Response(refusal, { status: 403 });
        if (!url) return new Response('Bad Request', { status: 400 });
        // /__hmr WebSocket upgrade — Bun-native API 사용 (Node 분기는 server.on('upgrade')).
        // upgrade 는 첫 await 전에 동기 실행돼 async fetch 여도 안전.
        if (isSocket) {
          if (server.upgrade(req)) return undefined;
          return new Response('Upgrade required', { status: 426 });
        }
        // 프록시 처리
        const forward = forwardAddress(url);
        if (forward) return fetch(forward);
        if (forward === null) return new Response('Bad Request', { status: 400 });

        const { status, body, headers } = await answer(url, header);
        return new Response(body, { status, headers });
      },
    };
    if (hmr) {
      serveOpts.websocket = {
        open(ws) {
          hmr.addBunClient(ws);
        },
        close(ws) {
          hmr.removeBunClient(ws);
        },
        message() {},
      };
    }
    if (useTls) {
      serveOpts.tls = {
        cert: globalThis.Bun.file(opts.certfile),
        key: globalThis.Bun.file(opts.keyfile),
      };
    }
    serverHandle = await resolveServePort(opts, (port) => {
      serveOpts.port = port;
      return globalThis.Bun.serve(serveOpts);
    });
  } else {
    // Node.js http/https
    // `//x` is a path here, not the address of another host.
    const requestUrl = (req) =>
      new URL(req.url.startsWith('/') ? `http://localhost${req.url}` : req.url);
    const serveRequest = async (req, res) => {
      const header = (name) => req.headers[name];
      const refusal = refuseRequest(header, names);
      if (refusal) {
        res.writeHead(403, { 'Content-Type': 'text/plain' });
        res.end(refusal);
        return;
      }
      // 프록시 처리
      const url = requestUrl(req);
      const forward = forwardAddress(url);
      if (forward === null) {
        res.writeHead(400);
        res.end('Bad Request');
        return;
      }
      if (forward) {
        try {
          const proxyRes = await fetch(forward, {
            method: req.method,
            headers: req.headers,
          });
          res.writeHead(proxyRes.status, Object.fromEntries(proxyRes.headers));
          const body = await proxyRes.arrayBuffer();
          res.end(Buffer.from(body));
        } catch {
          res.writeHead(502);
          res.end('Bad Gateway');
        }
        return;
      }

      const { status, body, headers } = await answer(url, header);
      res.writeHead(status, headers);
      res.end(body);
    };
    // A request that cannot be served must not end the server.
    const handler = (req, res) =>
      serveRequest(req, res).catch((err) => {
        console.error('[serve] request failed:', err);
        if (!res.headersSent) res.writeHead(500);
        res.end();
      });
    const server = useTls
      ? createHttpsServer(
          { cert: readFileSync(opts.certfile), key: readFileSync(opts.keyfile) },
          handler,
        )
      : createServer(handler);
    if (hmr) {
      server.on('upgrade', (req, socket) => {
        const refusal = refuseRequest((name) => req.headers[name], names, true);
        if (refusal) {
          socket.on('error', () => {});
          socket.end(
            `HTTP/1.1 403 Forbidden\r\nConnection: close\r\nContent-Type: text/plain\r\n\r\n${refusal}`,
          );
          return;
        }
        if (req.url.split('?')[0] !== APP_DEV_HMR_WS_PATH) {
          socket.destroy();
          return;
        }
        upgradedSockets.add(socket);
        socket.once('close', () => upgradedSockets.delete(socket));
        hmr.accept(req, socket);
      });
    }
    serverHandle = await resolveServePort(
      opts,
      (port) =>
        new Promise((resolveListen, rejectListen) => {
          const onError = (err) => {
            server.off('listening', onListening);
            rejectListen(err);
          };
          const onListening = () => {
            server.off('error', onError);
            resolveListen(server);
          };
          server.once('error', onError);
          server.once('listening', onListening);
          server.listen(port, opts.host);
        }),
    );
  }

  async function closeServerForRestart() {
    // #3779 follow-up — native watch worker thread 가 child process spawn 후에도 살아남으면
    // outdir 출력이 부모/자식 두 곳에서 일어나 race. emitRestartAfter 의 child spawn 전에 stop.
    // stop 자체가 throw 해도 server.close 는 시도 (HTTP 포트 해제 우선).
    // #3803 — stop() throw 시 nativeWatchHandle 을 null 하지 않고 유지 → 다음 호출에서 retry
    // 가능. 정상 path 에서만 null 로 갱신. idempotent stop (#3794 의 napi_remove_wrap) 라
    // 다음 시도도 안전.
    if (nativeWatchHandle) {
      try {
        nativeWatchHandle.stop();
        nativeWatchHandle = null;
      } catch (err) {
        console.error('[serve] native watch stop failed (will retry on next invocation):', err);
      }
    }
    if (!serverHandle) return;
    if (typeof serverHandle.stop === 'function') {
      await serverHandle.stop(true);
      return;
    }
    if (typeof serverHandle.close === 'function') {
      await new Promise((resolveClose, rejectClose) => {
        serverHandle.close((err) => (err ? rejectClose(err) : resolveClose()));
        // Node's closeAllConnections excludes upgraded WebSockets.
        serverHandle.closeAllConnections();
        for (const socket of upgradedSockets) socket.destroy();
      });
    }
  }

  const protocol = useTls ? 'https' : 'http';
  if (opts.logLevel !== 'silent') {
    console.error(`[serve] ${protocol}://${opts.host}:${opts.port}`);
  }

  // watch 시작 (번들 모드일 때)
  if (opts.watch && opts.bundle) {
    const { watch: fsWatch } = await import('node:fs');
    const outdirAbs = opts.outdir ? resolve(opts.outdir) : null;
    const outdirPrefix = outdirAbs ? `${outdirAbs}${sep}` : null;
    let debounceTimer = null;
    let rebuilding = false;
    const dirty = new Set();

    // #3796 — native watch handle 은 HTTP listen 전에 띄움 (위쪽 코드). 이 블록은
    // fsWatch + drain (CSS / sass / postcss / restart) 만 — JS 변경은 native watch 가 단독 처리.

    // HTML, public files and the assets they refer to reach the browser only when
    // the page is prepared again. Stays set until that succeeds, so an edit that
    // arrived together with a failing one is not lost.
    let pageStale = false;
    /** Whether the stale page can already have used one of the files that changed. */
    let pageUsedIt = false;

    // The entry changes with the HTML's script, and when the app starts or stops
    // needing a private copy (its first Sass file, a new PostCSS config). A running
    // watcher also keeps the paths it has found for stylesheets outside the app.
    async function followAppEntry(prepared) {
      opts._protectedInputs = prepared.protectedInputs;
      opts._sourceCopy = prepared.sourceCopy;
      const sameEntry = prepared.entryPaths.join('\0') === opts.entryPoints.join('\0');
      if (sameEntry && !prepared.stylesAdopted) return false;
      hmr?.clearError();
      await watchAppEntry(prepared.entryPaths);
      hmr?.broadcast({ type: HMR_MSG.FullReload, timestamp: Date.now() });
      if (opts.logLevel !== 'silent') {
        console.error(`[serve] ${sameEntry ? 'rebuilt' : 'entry changed, rebuilt'}`);
      }
      return true;
    }

    // Returns false when the change needs the full pipeline, which has then run
    // and reloaded the page.
    async function updateAppDevStyles(paths, styles) {
      const { pipeline, hrefs, recovered } = await appDev.updateStyles(paths);
      if (pipeline.length > 0) {
        await rebuildAppDevFull([...paths, ...pipeline]);
        return false;
      }
      // A script edit reaches this too. Its own build error must stay visible.
      if (styles.length > 0 || recovered) hmr?.clearError();
      for (const href of hrefs) {
        hmr?.broadcast({
          type: HMR_MSG.CssUpdate,
          ...(href === null ? {} : { href }),
          timestamp: Date.now(),
        });
      }
      if (hrefs.length > 0 && opts.logLevel !== 'silent') console.error('[serve] css updated');
      return true;
    }

    // #3779 — sass partial / 다중 sass 변경 (drain 의 sass 분기) 전용. SCSS dependents
    // 까지 재컴파일해야 하므로 full pipeline + FullReload. JS module 변경은 native watch
    // handle 이 단독 처리 — 이 함수는 더 이상 JS 분기에서 호출되지 않는다.
    async function rebuildAppDevFull(dirtyPaths = null) {
      fullRebuild = true;
      try {
        await runFullPipeline(dirtyPaths);
      } finally {
        fullRebuild = false;
      }
    }

    async function runFullPipeline(dirtyPaths) {
      const prepared = await appDev.prepare(dirtyPaths);
      pageStale = false;
      pageUsedIt = false;
      if (await followAppEntry(prepared)) return;
      const bundleResult = await runBundle(opts, config, web.blameOriginals);
      if (bundleResult.errors.length > 0) {
        hmr?.reportError(bundleResult.errors);
        return;
      }
      hmr?.clearError();
      appDev.publishBundleCss(
        bundleResult.outputFiles.map((file) => file.path),
        bundleResult.cssModules ?? [],
      );
      await appDev.afterBundle();
      hmr?.broadcast({ type: HMR_MSG.FullReload, timestamp: Date.now() });
      if (opts.logLevel !== 'silent') console.error('[serve] rebuilt');
    }

    async function drain() {
      if (rebuilding) return;
      rebuilding = true;
      const since = Date.now();
      try {
        while (dirty.size > 0 || stylesFound) {
          const paths = Array.from(dirty);
          dirty.clear();
          if (stylesFound) {
            stylesFound = false;
            await rebuildAppDevFull(paths);
            continue;
          }
          // A JS save and stylesheet creation can arrive in one fs.watch batch.
          // Keep the source mirror current even when native HMR handles the JS.
          const styles = paths.filter((p) => appDev.isCssLikeChange(p));
          const pageFiles = paths.filter((p) => appDev.affectsPage(p));
          if (pageFiles.length > 0) pageStale = true;
          if (pageFiles.some((p) => !appDev.isNewFile(p))) pageUsedIt = true;
          if (styles.some((p) => !appDev.isCssOnlyChange(p) || appDev.isPostcssConfig(p))) {
            await rebuildAppDevFull(paths);
            continue;
          }
          // issue #3861 — tempRoot 가 raw root 와 동기 안 되면 afterBundle 의 mirror 가
          // stale .css 를 outdir 에 다시 write 한다 (dual watch race). 번들러와 PostCSS
          // plugin 도 이 복사본을 읽으므로 스타일이 아닌 파일까지 전부 맞춘다.
          appDev.syncDirty(paths);
          if (paths.some((p) => appDev.isSassInput(p))) {
            // 단일 non-module `.scss/.sass` 변경 → 그 파일만 재컴파일하고 outdir mirror
            // 후 CssUpdate broadcast (BACKLOG #71). full pipeline rebuild + cpSync 회피.
            if (styles.length === 1 && appDev.isSassOnlyChange(styles[0])) {
              const hrefs = await appDev.rebuildScssIncremental(styles[0]);
              if (hrefs) {
                hmr?.clearError();
                for (const href of hrefs) {
                  hmr?.broadcast({ type: HMR_MSG.CssUpdate, href, timestamp: Date.now() });
                }
                if (opts.logLevel !== 'silent') console.error('[serve] sass updated');
              } else {
                // Keep the private tree: the native watcher follows its files.
                await rebuildAppDevFull(paths);
              }
            } else {
              // #71: sass 변경인데 fast-path 자격 없음(다른 root scss 가 @import 하는 partial,
              // 또는 다중 sass 변경) → full pipeline rebuild 로 dirty 의 transitive dependents 까지
              // 재컴파일. CSS-only 분기(afterBundle = postcss only)는 sass 를 재컴파일하지 않아
              // partial 변경 시 root scss 가 stale 로 남는다(code-review max 적발).
              await rebuildAppDevFull(paths);
            }
          } else if (!(await updateAppDevStyles(paths, styles))) {
            continue;
          }
          if (pageStale) {
            const prepared = await appDev.updatePage(pageFiles);
            const reload = pageUsedIt;
            pageStale = false;
            pageUsedIt = false;
            if (await followAppEntry(prepared)) continue;
            // A new file is only published. If the app imports it, that arrives as an update.
            if (!reload) continue;
            hmr?.clearError();
            hmr?.broadcast({ type: HMR_MSG.FullReload, timestamp: Date.now() });
            if (opts.logLevel !== 'silent') console.error('[serve] file changed, full reload');
          }
        }
      } catch (err) {
        web?.blameOriginals(err);
        console.error('[serve] rebuild error:', err);
        hmr?.reportThrownError(err);
      } finally {
        rebuilding = false;
        externalWatcher?.update(appDev.externalInputs(), since);
        if (dirty.size > 0 || stylesFound) drain();
      }
    }

    let stylesFound = false;
    refreshStyles = () => {
      stylesFound = true;
      void drain();
    };

    let watcher;
    let externalWatcher;
    watchRestartInputs(opts, async () => {
      await closeServerForRestart();
      clearTimeout(debounceTimer);
      watcher?.close();
      externalWatcher?.close();
    });
    if (appDev) {
      const dir = appDev.root;
      const onInput = (absPath) => {
        if (restarting || opts._restartInputs.has(absPath)) return;
        dirty.add(absPath);
        clearTimeout(debounceTimer);
        debounceTimer = setTimeout(drain, opts.watchDelay ?? 16);
      };
      const onAppFile = (filename) => {
        if (skipWatchPath(filename)) return;
        const absPath = resolve(dir, filename);
        if (outdirAbs && (absPath === outdirAbs || absPath.startsWith(outdirPrefix))) return;
        if (appDev.hasChanged(absPath)) onInput(absPath);
      };
      watcher = fsWatch(dir, { recursive: true }, (_event, filename) => onAppFile(filename));
      // macOS drops events when it is busy, and reports none until its watcher has really
      // started. The native watcher looks at the files. What both report counts once.
      const realDir = realpathSync(dir);
      noteChanges = (paths) => {
        for (const path of paths) {
          const name = relative(realDir, path);
          if (name.split(sep)[0] !== '..' && !isAbsolute(name)) onAppFile(name);
        }
      };
      // Saved during the first build.
      for (const path of appDev.allChanged()) onInput(path);
      attachWatcherErrorHandler(watcher, dir, opts.logLevel);
      externalWatcher = new web.ExternalInputWatcher({
        ignored: outdirAbs ? [dir, outdirAbs] : [dir],
        onChange: onInput,
        onError: (failed, err) => reportWatcherError(failed, err, opts.logLevel),
      });
      externalWatcher.update(appDev.externalInputs(), appDev.startedAt);
    }
  }

  // open browser
  if (opts.open) {
    const url = `${protocol}://${opts.host === '0.0.0.0' ? 'localhost' : opts.host}:${opts.port}`;
    const { exec } = await import('node:child_process');
    const cmd =
      process.platform === 'darwin' ? 'open' : process.platform === 'win32' ? 'start' : 'xdg-open';
    exec(`${cmd} ${url}`);
  }
}

// ─── Build dispatch ───

async function runTest262(opts) {
  const dir = opts.test262;
  if (!dir) throw new Error('--test262 requires a directory path');
  const { spawnSync } = await import('node:child_process');
  const result = spawnSync('zig', ['build', 'test262-run', '--', resolve(dir)], {
    cwd: resolve(dirname(fileURLToPath(import.meta.url)), '../../..'),
    stdio: 'inherit',
  });
  if (result.error) {
    throw new Error(`failed to run Test262 runner: ${result.error.message}`);
  }
  return { errors: result.status === 0 ? 0 : 1 };
}

/**
 * 단일/워크스페이스 흐름 공통 dispatch — 모드별 (`runServe`/`runWatch`/`runBundle`/`runTranspile`)
 * 진입점 호출 + bundle 의 user error 카운트 반환. caller (main / runWorkspace) 가 exit 처리.
 *
 * 반환 형태가 다른 두 호출 사이트의 drift 를 차단 — 모드 분기/추가가 1곳에서 끝남.
 */
async function dispatchBuild(opts, config, configEnv) {
  const rnBundle =
    opts.bundle &&
    opts.platform === 'react-native' &&
    !opts.appCommand &&
    !opts.serve &&
    !opts.watch;
  // The commands for a page name all flags that they cannot use.
  if (opts.hermesBytecode && !rnBundle && !opts.appCommand) {
    throw new Error('--hermes-bytecode needs a build with `zntc bundle --platform=react-native`');
  }
  if (opts.appCommand === 'build') {
    const result = await runAppBuild(opts, config, configEnv);
    return { errors: result.errors.length };
  }
  if (opts.appCommand === 'dev') {
    if (opts.platform === 'react-native') {
      // #2605 — RN dev server 는 별도 lazy import. cli-server-api / dev-middleware
      // / RN runtime peer optional.
      await runRnDev(opts, config);
      return { errors: 0 };
    }
    await runAppDev(opts, config, configEnv);
    return { errors: 0 };
  }
  if (opts.appCommand === 'preview') {
    await runAppPreview(opts);
    return { errors: 0 };
  }
  if (opts.serve) {
    printZntcBanner({
      flavor: 'web',
      version: getCliVersion(),
      silent: opts.logLevel === 'silent',
    });
    await runServe(opts, config);
    return { errors: 0 };
  }
  if (opts.watch) {
    await runWatch(opts, config);
    return { errors: 0 };
  }
  if (rnBundle) {
    // #2540 PR #7 — RN platform 시 @zntc/react-native 의 preset 호출. lazy
    // import 라 web/transpile/bundle 일반 사용자 영향 0.
    const result = await runRnBundle(opts, config);
    return { errors: result.errors.length };
  }
  if (opts.bundle) {
    const result = await runBundle(opts, config);
    return { errors: result.errors.length };
  }
  return { errors: await runTranspile(opts) };
}

// ─── Workspace mode (#2111) ───

// Clone after all selected configs have loaded. Every output preflight then
// protects the full input set, including configs used by later targets.
function buildSubOpts(opts, w, merged) {
  const subOpts = structuredClone(opts);
  applyCliConfig(subOpts, merged, w.environment);

  subOpts.entryPoints = subOpts.entryPoints.map((p) => resolve(w.cwd, p));
  subOpts.watchFolders = subOpts.watchFolders.map((p) => resolve(w.cwd, p));
  if (subOpts.outdir) subOpts.outdir = resolve(w.cwd, subOpts.outdir);
  if (subOpts.outfile) subOpts.outfile = resolve(w.cwd, subOpts.outfile);
  if (subOpts.appCommand === 'dev' || subOpts.appCommand === 'build') {
    subOpts.appRoot = resolve(w.cwd, subOpts.appRoot ?? '.');
  }

  return subOpts;
}

/**
 * `zntc.workspace.{ts,...}` 가 발견되면 단일 build 대신 워크스페이스 fan-out 으로 전환.
 *
 * 흐름:
 *  1. workspace 파일 로드 → `identifyWorkspaceEntries` (config 로드 없는 식별 단계)
 *  2. `--workspace=<name>` 필터 즉시 적용 — 비싼 TS config 로드를 N-1 회 회피
 *  3. 필터 후 entries 의 config 를 `Promise.all` 로 병렬 로드
 *  4. root config (`zntc.config.*`) 가 같은 디렉토리에 있으면 모든 entry 가 상속
 *  5. 각 entry 마다: opts clone → entry config + root config 머지 → entry.cwd 기준 path 정규화 → build
 *
 * `serve`/`watch` 는 워크스페이스에서 의미가 모호 (어느 entry 를 watch?) — 다중 entry 시 reject.
 * `--workspace=<name>` 필터로 단일 entry 만 남기면 serve/watch 허용.
 */
async function runWorkspace(opts, workspacePath, onInput) {
  // workspace 모드는 root/entry config 가 본질이라 --no-config 미적용. silent
  // 무시는 혼란을 주므로 1회 경고.
  if (opts.noConfig) {
    console.warn('zntc: --no-config is ignored in workspace mode (--workspace)');
  }
  const rootDir = dirname(resolve(workspacePath));
  const rootEnv = loadCliEnvironment(opts, rootDir, onInput);
  let entries;
  try {
    entries = await loadWorkspace(workspacePath, rootEnv.env);
  } catch (err) {
    const reason = err instanceof Error ? err.message : String(err);
    throw new Error(`failed to load workspace — ${reason}`);
  }

  // 식별 단계 — config 로드 없이 cwd/name/source 만. 필터 후에만 실제 config 로드.
  const ids = identifyWorkspaceEntries(entries, rootDir, onInput);
  const filtered = filterWorkspaces(ids, opts.workspace);
  if (resumedWatch && !filtered.length) throw new Error('workspace has no entries');

  if (filtered.length > 1 && (opts.serve || opts.watch)) {
    throw new Error(
      `workspace serve/watch requires --workspace=<name> filter (matched ${filtered.length} entries)`,
    );
  }

  // Filter before loading package settings. A "." target inherits the already
  // loaded root, and inline entries only add their own fields and extends.
  const [rootConfig, ...resolved] = await Promise.all([
    loadDirectoryConfig(
      findDirectoryConfig(rootDir, rootEnv.env.mode, onInput),
      rootEnv.env,
      onInput,
    ),
    ...filtered.map(async (w) => {
      const environment = loadCliEnvironment(opts, w.cwd, onInput, rootEnv);
      let config = {};
      if (w.inlineConfig) {
        config = await loadIdentifiedConfig(w, environment.env, onInput);
      } else if (w.cwd !== rootDir) {
        const paths = findDirectoryConfig(w.cwd, environment.env.mode, onInput);
        config = (await loadDirectoryConfig(paths, environment.env, onInput)) ?? {};
      }
      return { ...w, config, environment };
    }),
  ]);
  if (rootConfig && opts.logLevel !== 'silent') {
    warnUnknownKeys(rootConfig, KNOWN_CONFIG_KEYS, { sourceLabel: 'zntc.config' });
  }

  if (opts.logLevel !== 'silent') {
    const filterMsg = opts.workspace ? ` (filtered by name='${opts.workspace}')` : '';
    console.error(
      `@zntc/core: workspace ${workspacePath} → ${resolved.length} entr${
        resolved.length === 1 ? 'y' : 'ies'
      }${filterMsg}`,
    );
  }

  let exitCode = 0;
  for (const w of resolved) {
    if (opts.logLevel !== 'silent') {
      console.error(`\n--- workspace: ${w.name} (cwd=${w.cwd}, source=${w.source}) ---`);
    }
    const merged = configForCommand(
      opts,
      rootConfig ? mergeUserConfigs(rootConfig, w.config) : w.config,
    );

    if (opts.logLevel !== 'silent' && Object.keys(w.config).length > 0) {
      warnUnknownKeys(w.config, KNOWN_CONFIG_KEYS, { sourceLabel: `workspace[${w.name}]` });
    }

    const subOpts = buildSubOpts(opts, w, merged);

    if (missingEntry(subOpts)) {
      if (opts.logLevel !== 'silent') {
        console.error(`@zntc/core: workspace '${w.name}' has no entryPoints — skipping`);
      }
      continue;
    }

    try {
      validateTsConfigRaw(subOpts.tsconfigRaw);
      init();
      const r = await dispatchBuild(subOpts, merged, w.environment.env);
      if (r.errors > 0) exitCode = 1;
    } catch (err) {
      if (resumedWatch) throw err;
      console.error(`error [workspace ${w.name}]: ${err.message}`);
      exitCode = 1;
    }
  }
  if (exitCode !== 0) process.exit(exitCode);
}

// ─── Main ───

async function main() {
  const opts = parseArgs(process.argv);
  if (resumedWatch) opts.clean = false;

  // --color/--no-color 를 NO_COLOR/FORCE_COLOR env 로 환원 (명시 flag 가 기존 env override).
  applyColorPreference(opts.color);

  if (opts.help) {
    printUsage(opts.usageCommand);
    return;
  }

  if (opts.version) {
    console.log(getCliVersion() ?? 'unknown');
    return;
  }

  if (opts.parseError) {
    printUsage(opts.usageCommand, console.error);
    process.exit(1);
  }

  // --test262 는 zig 서브프로세스로 위임. config / NAPI dlopen 모두 불필요 — early dispatch.
  if (opts.test262 !== undefined) {
    if (!opts.test262) {
      printUsage(opts.usageCommand, console.error);
      process.exit(1);
    }
    try {
      const r = await runTest262(opts);
      if (r.errors > 0) process.exit(1);
    } catch (err) {
      console.error(`error: ${err.message}`);
      process.exit(1);
    }
    return;
  }

  // verify 는 Playwright 만 호출 — config / NAPI dlopen 불필요. test262 와 동일한 early dispatch.
  if (opts.appCommand === 'verify') {
    try {
      const { runVerify } = await import('./verify.mjs');
      const r = await runVerify(opts);
      process.exit(r.exitCode);
    } catch (err) {
      console.error(`error: ${err.message}`);
      process.exit(1);
    }
  }

  // RN dev/build 의 positional arg 는 entry point (파일) — web 처럼 appRoot (디렉토리)
  // 가 아니라서 그대로 두면 envDir 가 파일을 가리켜 `.env` 로딩에서 ENOTDIR 발생.
  // entry → entryPoints[0] 로 옮기고, entry 가 속한 앱의 폴더를 appRoot 로 사용.
  if (
    (opts.appCommand === 'dev' || opts.appCommand === 'build') &&
    opts.platform === 'react-native' &&
    opts.appRoot
  ) {
    const entryArg = opts.appRoot;
    if (opts.entryPoints.length === 0) {
      // The config can name another root than the current folder.
      opts.entryPoints.push(existsSync(entryArg) ? resolve(entryArg) : entryArg);
    }
    opts.appRoot = opts.rnProjectRoot ?? reactNativeRoot(entryArg);
  }

  // workspace 자동 탐색 — `--workspace-config <path>` 명시 또는 cwd 의 zntc.workspace.*
  // 발견 시 워크스페이스 fan-out 모드로 분기. 나머지 단일 build 흐름은 우회.
  const onInput = collectConfigInputs(opts);
  try {
    await runConfigured(opts, onInput);
  } catch (err) {
    // A replacement process may see a partial save, a temporarily missing
    // extends or a broken plugin. Leave the last published files in place.
    if (!resumedWatch || !opts._restartInputs.size) throw err;
    if (opts.watchJson) {
      console.log(JSON.stringify({ type: 'rebuild', success: false, error: String(err) }));
    } else {
      console.error('[watch] ' + err);
    }
    watchRestartInputs(opts, () => {});
  }
}

async function runConfigured(opts, onInput) {
  const workspacePath = opts.workspaceConfig
    ? resolve(opts.workspaceConfig)
    : findWorkspacePath(process.cwd(), onInput);
  if (workspacePath) {
    onInput(workspacePath);
    if (opts.workspaceConfig && !existsSync(workspacePath)) {
      throw new Error(`failed to load workspace — file not found: ${workspacePath}`);
    }
    await runWorkspace(opts, workspacePath, onInput);
    return;
  }

  const cwd = getAutoConfigSearchDir(opts);
  const explicit = !opts.noConfig && opts.configPath ? resolve(opts.configPath) : null;
  if (explicit) {
    onInput(explicit);
    if (!existsSync(explicit))
      throw new Error(`failed to load config — file not found: ${explicit}`);
  }
  const paths = opts.noConfig
    ? null
    : findDirectoryConfig(cwd, cliContext(opts).mode, onInput, explicit);
  // Print usage without opening the native addon unless a config may supply entries.
  if (!paths && missingEntry(opts)) {
    printUsage(opts.usageCommand, console.error);
    process.exit(1);
  }
  const environment = loadCliEnvironment(opts, cwd, onInput);
  const config = configForCommand(opts, await loadDirectoryConfig(paths, environment.env, onInput));
  if (config && opts.logLevel !== 'silent') {
    warnUnknownKeys(config, KNOWN_CONFIG_KEYS, { sourceLabel: 'zntc.config' });
  }
  applyCliConfig(opts, config, environment);

  if (missingEntry(opts)) {
    printUsage(opts.usageCommand, console.error);
    process.exit(1);
  }

  try {
    // raw tsconfig 입력 사전 검증 — NAPI 가 silent fallback 이라 invalid 라도 진입은 가능,
    // 사용자 디버깅 편의를 위해 여기서 명시 에러로 실패시킨다.
    validateTsConfigRaw(opts.tsconfigRaw);
    init();
    const r = await dispatchBuild(opts, config, environment.env);
    if (r.errors > 0) process.exit(1);
  } catch (err) {
    if (resumedWatch) throw err;
    console.error(`error: ${err.message}`);
    process.exit(1);
  }
}

main();
