import {
  cpSync,
  existsSync,
  readFileSync,
  realpathSync,
  rmdirSync,
  rmSync,
  statSync,
} from 'node:fs';
import { createHash } from 'node:crypto';
import { basename, dirname, join, relative, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  loadEnv,
  normalizeAppBase,
  type AppDevPrepareOptions,
  prepareAppDevSync,
  validateOutputArtifacts,
  writeOutputArtifacts,
} from '@zntc/core';

import { createExternalInputFilter, type ExternalInputs } from './external-inputs.ts';
import { applyHtmlEnvTokens } from './html-env.ts';
import {
  cleanupPostcssTempRoot,
  createPrivateCopyRoot,
  describePrivateCopy,
  leavePrivateCopy,
  link,
  linkFallbackPackages,
  linkSurroundings,
  type SourceCopy,
} from './private-copy.ts';

import {
  APP_DEV_BUNDLE_CSS,
  injectAppDevCssLinks,
  injectAppDevHmrClient,
  pruneAppDevCssLinks,
  injectAppDevReactRefreshPreamble,
} from './inject.ts';
import { buildReactRefreshPreamble } from './react-refresh-preamble.ts';
import { SeenFiles } from './seen-files.ts';
import {
  cssModuleGeneratedCssPath,
  cssModuleProxyPath,
  isCssModuleFile,
  transformCssModules,
} from './style/css-modules.ts';
import {
  findDependentStylesheets,
  isInside,
  type StylesheetGraph,
  toApplicationInputs,
} from './style/dependencies.ts';
import { type NodeRequire } from './style/loader.ts';
import { collectAppFiles, isSkippedDirName } from './style/loader.ts';
import { isFile, OutsideStyles } from './style/outside.ts';
import {
  findPostcssConfig,
  isCssFile,
  isPostcssConfigFile,
  type AppDevPostcssResult,
  loadAppPostcss,
  type PostcssOverride,
  processStylesheets,
  runPostcssForAppDev,
  type StylesheetUpdate,
} from './style/postcss.ts';
import {
  compileSassFile,
  CSS_PREPROCESSOR_EXTENSIONS,
  cssPreprocessorOutputPath,
  cssPreprocessorProxyPath,
  isCssModulePreprocessorFile,
  isCssPreprocessorFile,
  loadSassCompiler,
  transformCssPreprocessors,
} from './style/sass.ts';
import { joinUrl } from './url.ts';

interface ConfigEnv {
  mode: string;
  command?: string;
}

export interface AppDevControllerOptions {
  allowOverwrite?: boolean;
  clean?: boolean;
  /** @internal Config files loaded by the CLI. */
  _configInputs?: string[];
  /** @internal CLI snapshot used for JS defines and native %KEY% expansion. */
  _envValues?: Record<string, string>;
  /** @internal File-only HTML variables from the CLI, including workspace defaults. */
  _htmlEnv?: Record<string, string>;
  outdir?: string | undefined;
  base?: string | undefined;
  publicPath?: string | undefined;
  appRoot?: string | undefined;
  /** React Fast Refresh preamble(`/__zntc_react_refresh__`) 을 HTML 에 주입할지.
   *  react 미설치(=비-React 앱)면 주입 자체를 스킵(404 노이즈 방지). */
  reactRefresh?: boolean | undefined;
  entryHtml?: string | undefined;
  publicDir?: string | false | undefined;
  envDir?: string | undefined;
  envPrefixes?: readonly string[] | undefined;
  logLevel?: string | undefined;
  /** caller-side pre-warm PostCSS override (RFC #3833 v3 D1a'' Phase 2). 사용자
   *  explicit `plugins: [css({postcss:{...override}})]` 의 옵션을 runAppDev 가
   *  추출해 controller 에 전달. prepare 의 `postcssOverride` + afterBundle 의
   *  `runPostcssForAppDev` override 둘 다에 동일 값. build path 와 dev path 의
   *  PostCSS plugin set 일치 (dev/build divergence 해소). */
  postcssOverride?: PostcssOverride | null;
  /** issue #3857 — css({root}) 단독 명시 시 findPostcssConfig search base.
   *  controller 가 prepareAppCssPipelineRoot 의 cssAutoDiscoverRoot 옵션으로
   *  forward. monorepo edge (app 이 sub-package, postcss.config 가 monorepo root). */
  cssAutoDiscoverRoot?: string | null;
}

export interface AppDevControllerDeps {
  /** dev/build 의 NAPI sync wrapper — core 가 이미 세션에서 init 됐다고 가정. */
  fallbackRequire: NodeRequire;
  /** zntc CLI 의 node_modules — app 에 node_modules 가 없으면 symlink 대상. */
  cliNodeModules: string;
}

interface PipelineCache {
  sourceInputs: string[];
  stylePipelineFiles: string[];
}

export interface PrepareAppCssPipelineRootOptions {
  /** 이전 prep 의 tempRoot — incremental 재사용. null 이면 새로 mkdtemp. */
  existingTempRoot?: string | null;
  /** dirty 파일 path. existingTempRoot 와 함께 — 그 파일들만 sync. */
  dirtyPaths?: readonly string[] | null;
  /** 이전 prep 의 stylePipelineFiles — 구조 변화 없으면 재사용. */
  cache?: PipelineCache | null;
  /** sass @import reverse-dep 맵(tempRoot 기준 path): dep → 그 dep 을 import 한 파일들. dev 세션이
   *  소유하고 prep 마다 갱신/조회한다. dirty 한 sass 가 다른 root scss 의 dep 이면 그 root 도 재컴파일
   *  대상에 transitive 추가 — partial(`_x.scss`) 변경 시 stale CSS 방지 (#71). */
  sassReverseDep?: Map<string, Set<string>> | null;
  /** caller-side pre-warm 으로 전달되는 PostCSS override (RFC #3833 v3 D1a''). 사용자
   *  explicit `plugins: [css({ postcss: {...override} })]` 의 옵션을 runAppBuild 가
   *  추출해 prepareAppCssPipelineRoot 로 전달. truthy + plugins.length>0 면 자동 발견
   *  skip 후 override 직접 사용. sync dispatcher × async onLoad 충돌 회피용 path. */
  postcssOverride?: PostcssOverride | null;
  /** issue #3857 — css({root}) 단독 명시 (postcss override 없이) 시 root 가
   *  auto-discover path 의 findPostcssConfig 시작 base 로 사용되게 caller 가
   *  전달. monorepo edge: app 이 sub-package, postcss.config 가 monorepo root.
   *  미지정 시 root 인자 사용 — 기존 동작 유지. */
  cssAutoDiscoverRoot?: string | null;
  /** Stylesheets from outside the application to process as well. */
  outsideStyles?: OutsideStyles;
}

export interface AppCssPipelineResult {
  /** Original inputs, even when the native graph uses the prepared copies. */
  sourceInputs: string[];
  tempRoot: string;
  /** For the bundler, which is given paths of the original sources too. */
  sourceCopy: SourceCopy;
  generatedCssAbsPaths: string[];
  cache: PipelineCache;
  /** issue #3850 — PostCSS message 의 deps/dirDeps 보존. afterBundle skipPostcssRun
   *  path 가 watch trigger 정합 위해 사용 (tailwind `@source` 같은 dir-dep). */
  postcssDeps?: Set<string>;
  postcssDirDeps?: Set<string>;
  /** The same inputs per stylesheet, in application paths. Absent when PostCSS was skipped. */
  postcssGraph?: StylesheetGraph;
  usesPostcss: boolean;
}

/**
 * (#4675) 심볼릭 링크를 푼 절대경로. 풀 수 없으면(아직 없는 파일 등) 원본 그대로.
 * macOS 의 `/var` → `/private/var` 처럼, 같은 위치를 가리키는 두 철자를 맞추는 데 쓴다.
 */
function realPathOr(p: string): string {
  try {
    return realpathSync(p);
  } catch {
    return p;
  }
}

/** Sass / CSS Modules 의 generated peer 산출물 path — 삭제된 source 의 stale orphan 정리용. */
function generatedPeerPaths(srcPath: string): string[] {
  if (isCssPreprocessorFile(srcPath)) {
    return [cssPreprocessorOutputPath(srcPath), cssPreprocessorProxyPath(srcPath)];
  }
  if (isCssModuleFile(srcPath)) {
    return [cssModuleGeneratedCssPath(srcPath), cssModuleProxyPath(srcPath)];
  }
  return [];
}

/**
 * Public files are served as they are, so always read the originals. A relative
 * path outside the application means something else in the private copy.
 */
export function resolvePublicDir(root: string, publicDir?: string | false): string | false {
  return publicDir === false ? false : resolve(root, publicDir ?? 'public');
}

/**
 * Incremental: dirty 만 root → tempRoot 로 mirror. 비싼 cpSync 는 변경분만.
 * 삭제된 source 는 tempRoot 의 generated peer (sass/.module.css 산출물) 까지 함께 정리.
 */
function syncDirtyFilesIntoTempRoot(
  root: string,
  tempRoot: string,
  dirtyPaths: readonly string[],
): void {
  // The edit may refer to a neighbour of the application that is new as well.
  linkSurroundings(tempRoot);
  const mirrors = [];
  const removed = [];
  for (const abs of dirtyPaths) {
    const rel = relative(root, abs);
    if (!rel || !isInside(root, abs)) continue;
    const dst = join(tempRoot, rel);
    // A copied link leads to the edited file itself.
    if (realPathOr(dst) === realPathOr(abs)) continue;
    const source = statSync(abs, { throwIfNoEntry: false });
    if (source) {
      if (source.isFile()) mirrors.push({ path: rel, contents: readFileSync(abs) });
    } else if (existsSync(dst)) {
      removed.push(dst, ...generatedPeerPaths(dst));
    }
  }
  // Preserve the watched inode on updates (#4682). Check the temporary copies
  // too, since a symlink copied from the original tree may lead back to it.
  writeOutputArtifacts(mirrors, { entryPoints: [...dirtyPaths], outdir: tempRoot });
  for (const dst of removed) rmSync(dst, { force: true, recursive: true });
}

/**
 * App root 의 source 트리를 temp dir 로 cp + node_modules 는 symlink. 결과 tempRoot
 * 에서 sass / postcss / css-modules 가 mutable 하게 동작.
 */
/**
 * (#4674) 파이프라인이 **source 로 보지 않는** 디렉토리 — 단일 소스.
 *
 * 복사(`copyAppRootForPostcss`)와 탐색(`collectAppFiles`)이 **같은 목록**을 써야 한다.
 * 예전엔 복사만 `.zntc-dev` 를 제외하고 탐색은 `outdir` 하나만 제외해서, `zntc dev` 를
 * 한 번 돌린 프로젝트에서 `zntc build` 가 죽었다 — 탐색이 `.zntc-dev/x.module.css` 를
 * CSS Module 로 잡는데 복사본엔 그 파일이 없어 ENOENT.
 */
export function postcssExcludedDirs(root: string, outdir: string, extra?: string): string[] {
  const dirs = [
    outdir,
    join(root, 'node_modules'),
    join(root, '.git'),
    join(root, 'dist'),
    join(root, '.zntc-dev'),
  ];
  if (extra) dirs.push(extra);
  return dirs.map((d) => resolve(d));
}

function copyAppRootForPostcss(
  root: string,
  outdir: string,
  phase: string,
  cliNodeModules: string,
  sourceInputs: string[],
): string {
  const tempRoot = createPrivateCopyRoot(root, phase);
  const skip = new Set(postcssExcludedDirs(root, outdir, tempRoot));
  // The application may be opened through a link, which would be copied as such.
  const realRoot = realpathSync(root);
  // Packages are read where they are, also those of a part of the application.
  const packages: string[] = [];
  cpSync(realRoot, tempRoot, {
    recursive: true,
    dereference: false,
    filter(source: string): boolean {
      const abs = join(resolve(root), relative(realRoot, source));
      if (abs === resolve(root)) return true;
      // (#4678) 탐색(`walkFiles`)과 **같은 이름 규칙**을 쓴다. 복사만 걸러내고 탐색이
      // 안 걸러내면 탐색만 잡은 파일을 복사본에서 열다 죽는다(#4674 가 그 사고였다).
      if (isSkippedDirName(basename(abs))) {
        if (basename(abs) === 'node_modules') packages.push(relative(realRoot, source));
        return false;
      }
      for (const ignored of skip) {
        if (abs === ignored || abs.startsWith(`${ignored}${sep}`)) return false;
      }
      sourceInputs.push(abs);
      return true;
    },
  });
  for (const place of packages) link(join(realRoot, place), join(tempRoot, place), true);
  if (!existsSync(join(root, 'node_modules'))) linkFallbackPackages(tempRoot, cliNodeModules);
  return tempRoot;
}

/**
 * postcss config + sass / css-modules 처리를 위한 temp root 준비. 입력 source 는
 * tempRoot 로 cp 되어 mutable, 출력 (`.css` / `.module.zntc.css` / `.css.js` proxy)
 * 도 같은 tempRoot 에 emit. 호출자가 generatedCssAbsPaths 를 받아 outdir mirror.
 *
 * Incremental — existingTempRoot + dirtyPaths 가 있으면 그 파일만 cp / 삭제 처리,
 * cache 가 있으면 stylePipelineFiles tree walk 도 skip.
 */
/** #71: sass `loadedUrls`(전이 @import, 자기 자신 포함)로 reverse-dep 맵(dep → 그것을 import 한
 *  파일들)을 갱신. self/비-file URL 제외. dep 맵은 누적 — 삭제된 import 의 stale entry 는 과잉
 *  재컴파일(느릴 뿐 correctness 안전)이라 정리하지 않는다. `toSource` 는 보고된 경로를 사용자가
 *  수정하는 파일의 경로로 바꾼다. */
export function recordSassReverseDep(
  reverseDep: Map<string, Set<string>>,
  file: string,
  loadedUrls: readonly URL[],
  toSource: (path: string) => string = (path) => path,
): void {
  for (const url of loadedUrls) {
    let dep: string;
    try {
      dep = toSource(fileURLToPath(url));
    } catch {
      continue;
    }
    if (dep === file) continue;
    let set = reverseDep.get(dep);
    if (!set) {
      set = new Set();
      reverseDep.set(dep, set);
    }
    set.add(file);
  }
}

export async function prepareAppCssPipelineRoot(
  root: string,
  outdir: string,
  configEnv: ConfigEnv,
  logLevel: string | undefined,
  phase: string,
  deps: AppDevControllerDeps,
  options: PrepareAppCssPipelineRootOptions = {},
): Promise<AppCssPipelineResult | null> {
  const {
    existingTempRoot = null,
    dirtyPaths: editedPaths = null,
    cache = null,
    sassReverseDep = null,
    postcssOverride = null,
    cssAutoDiscoverRoot = null,
  } = options;
  const { outsideStyles } = options;
  const { fallbackRequire, cliNodeModules } = deps;
  // configPath 자동 발견은 override 없을 때만 필요. override 가 있으면 자동 발견 skip.
  // issue #3857 — cssAutoDiscoverRoot 가 있으면 그것을 findPostcssConfig 시작 base
  // 로 사용 (monorepo edge: app 이 sub-package, postcss.config 가 monorepo root).
  const configPath = postcssOverride ? null : findPostcssConfig(cssAutoDiscoverRoot ?? root);
  // /code-review max #2 — 사용자가 cssAutoDiscoverRoot 명시했는데 그 path 에서
  // postcss.config 발견 못 했을 때 silent skip 회피. issue #3857 의 silent ignore
  // 패턴 재발 차단 — typo (`css({root:'/wrong/path'})`) 진단 가시화.
  if (cssAutoDiscoverRoot && !configPath && !postcssOverride && logLevel !== 'silent') {
    console.error(
      `[postcss] css({root}) 명시 — ${cssAutoDiscoverRoot} 에서 postcss.config.* 발견 못함 — auto-discover skip`,
    );
  }
  // F1 cache: 이전 prep 의 stylePipelineFiles 를 재사용. 호출자가 구조 변화 (.scss/.module.css
  // 추가/삭제) 시 cache=null 로 무효화한다. 재사용이면 full tree walk 를 통째 회피.
  const stylePipelineFiles =
    cache?.stylePipelineFiles ??
    collectAppFiles(root, {
      // (#4674) 복사 제외와 **같은 목록**. 어긋나면 탐색만 잡은 파일을 복사본에서 열다 죽는다.
      skipDirs: postcssExcludedDirs(root, outdir),
      predicate: (path) => isCssPreprocessorFile(path) || isCssModuleFile(path),
    });
  const preprocessorFiles = stylePipelineFiles.filter(isCssPreprocessorFile);
  const moduleFiles = stylePipelineFiles.filter(isCssModuleFile);
  const needsSource = preprocessorFiles.length > 0 || moduleFiles.length > 0;

  // configPath 자동 발견 결과 + needsSource(sass/css-modules) + override 셋 중 하나라도
  // 있어야 prepare 진행. override 가 있으면 configPath 가 null 이어도 prepare 필요.
  if (!configPath && !needsSource && !postcssOverride && !outsideStyles?.size) return null;
  // Incremental 모드에서 dirty 가 모두 non-CSS 면 postcss prep 도 skip — 이미 이전 prep
  // 결과가 tempRoot 에 살아 있다. CSS / SCSS / postcss config 가 dirty 일 때만 재실행.
  const postcssRelevant =
    !(existingTempRoot && editedPaths) ||
    editedPaths.some((p) => isCssFile(p) || isCssPreprocessorFile(p) || isPostcssConfigFile(p));
  // PostCSS rewrites the private copies in place. Another pass must start from
  // the original sources again, or every plugin runs on its own output.
  const restoresStyles =
    postcssRelevant &&
    editedPaths &&
    (configPath || postcssOverride || editedPaths.some(isPostcssConfigFile));
  const dirtyPaths = restoresStyles
    ? Array.from(
        new Set([
          ...editedPaths,
          ...collectAppFiles(root, {
            skipDirs: postcssExcludedDirs(root, outdir),
            predicate: (path) => isCssFile(path) || isCssPreprocessorFile(path),
          }),
        ]),
      )
    : editedPaths;
  // Incremental: existing tempRoot 가 있으면 dirty 파일만 sync (BACKLOG #70). 초기 빌드는
  // 전체 cpSync. dirtyPaths 가 null 이면 안전쪽 fallback 으로 간주해 full sync.
  const sourceInputs = cache?.sourceInputs ?? [];
  const tempRoot =
    existingTempRoot ?? copyAppRootForPostcss(root, outdir, phase, cliNodeModules, sourceInputs);
  if (existingTempRoot && !cache)
    sourceInputs.push(...collectAppFiles(root, { skipDirs: postcssExcludedDirs(root, outdir) }));
  if (dirtyPaths?.length) {
    const known = new Set(sourceInputs);
    for (const p of dirtyPaths) if (!known.has(p) && existsSync(p)) sourceInputs.push(p);
  }
  const outsideInputs = outsideStyles?.inputs().files ?? [];
  for (const path of configPath ? [configPath, ...outsideInputs] : outsideInputs) {
    if (!sourceInputs.includes(path)) sourceInputs.push(path);
  }
  const isIncremental = existingTempRoot && dirtyPaths;
  if (isIncremental && dirtyPaths) {
    syncDirtyFilesIntoTempRoot(root, tempRoot, dirtyPaths);
  }

  // Inputs outside the application have no private copy.
  const toTemp = (path: string): string =>
    isInside(root, path) ? join(tempRoot, relative(root, path)) : path;
  // #71: sass 컴파일이 보고한 전이 @import(loadedUrls)로 reverse-dep 맵을 갱신. null 이면 no-op.
  const recordSassDeps = (file: string, loadedUrls: readonly URL[]): void => {
    if (sassReverseDep) {
      recordSassReverseDep(sassReverseDep, file, loadedUrls, (path) =>
        leavePrivateCopy(tempRoot, path),
      );
    }
  };
  // Incremental 모드에서 transforms 가 다시 계산할 dirty 입력 set 을 미리 만든다.
  // — sass: dirty `.scss/.sass` 만 컴파일
  // — css-modules: dirty `.module.css` (또는 dirty `.module.scss` 의 sass 산출물) 만 scoping
  // 단일 plain CSS 와 그 dependents 는 여기까지 오지 않고 updateStyles 가 처리한다.
  let dirtySassSet: Set<string> | null = null;
  let dirtyModuleSet: Set<string> | null = null;
  if (isIncremental && dirtyPaths) {
    const dirtyTempPaths = dirtyPaths.map(toTemp);
    dirtySassSet = new Set(
      dirtyTempPaths.filter((p) => isCssPreprocessorFile(p) || sassReverseDep?.has(p)),
    );
    // #71: dirty sass 를 @import 한 root scss 도 재컴파일 대상에 transitive 추가(reverse-dep).
    // partial(`_vars.scss`)만 dirty 여도 그것을 쓰는 `style.scss` 가 stale 로 남지 않도록.
    if (sassReverseDep) {
      const queue = [...dirtySassSet];
      while (queue.length > 0) {
        const dep = queue.pop() as string;
        const dependents = sassReverseDep.get(dep);
        if (!dependents) continue;
        for (const dependent of dependents) {
          if (!dirtySassSet.has(dependent)) {
            dirtySassSet.add(dependent);
            queue.push(dependent);
          }
        }
      }
    }
    dirtyModuleSet = new Set(dirtyTempPaths.filter((p) => isCssModuleFile(p)));
    // dirty `.module.scss` → sass 산출물 `.module.css` 도 css-modules dirty 입력에 포함.
    for (const sassDirty of dirtySassSet) {
      const cssOut = cssPreprocessorOutputPath(sassDirty);
      if (isCssModuleFile(cssOut)) dirtyModuleSet.add(cssOut);
    }
  }

  // 파이프라인 순서 (유지 필수):
  //  1. Sass: `*.scss/.sass` → `*.css` (`.module.scss` 면 `.module.css` 가 새로 생김)
  //  2. PostCSS: 모든 `*.css` 에 변환 적용 (Tailwind 등이 `@apply` 같은 룰 주입)
  //  3. CSS Modules: postcss 가 주입한 `.injected` 같은 selector 까지 scoping
  // 순서가 바뀌면 postcss 가 추가한 selector 가 scoped 안 되거나 sass 미컴파일 상태로
  // postcss 가 돌아 깨진다 — 통합 테스트 `Sass output flows through PostCSS before CSS Modules scoping` 참고.
  // A copied link under a generated CSS or proxy name must never redirect a
  // preprocessor write to the original application.
  const peers = new Set<string>();
  for (const file of stylePipelineFiles) {
    for (const peer of generatedPeerPaths(file)) peers.add(relative(root, peer));
    if (isCssModulePreprocessorFile(file)) {
      peers.add(relative(root, cssModuleGeneratedCssPath(cssPreprocessorOutputPath(file))));
    }
  }
  if (peers.size) {
    validateOutputArtifacts(
      Array.from(peers, (path) => ({ path, contents: new Uint8Array() })),
      { entryPoints: sourceInputs, outdir: tempRoot },
    );
  }
  const sassOutputs = transformCssPreprocessors(
    tempRoot,
    preprocessorFiles.map(toTemp),
    logLevel,
    fallbackRequire,
    { dirtyOnly: dirtySassSet, onDeps: recordSassDeps },
  );
  // issue #3850 — processStylesheets 가 알려 준 입력 보존. afterBundle
  // 의 skipPostcssRun path 가 tailwind @source 같은 dir-dep watch trigger 정합
  // 위해 사용. **postcssRelevant=false (incremental dirty=non-CSS)** 면 PostCSS
  // 호출 skip 후 undefined 반환 — controller 가 이전 prep 의 deps/dirDeps 를
  // carry-over (회귀 가드: /code-review max #1). prep 마다 빈 set 으로 reset
  // 하면 .ts 파일 1개 edit 만 해도 tailwind @source dir-dep 손실.
  let postcssDeps: Set<string> | undefined;
  let postcssDirDeps: Set<string> | undefined;
  let postcssGraph: StylesheetGraph | undefined;
  // A first run processes everything, and so does one after a change of the configuration.
  const outsideStale =
    isIncremental && !editedPaths?.some(isPostcssConfigFile)
      ? (outsideStyles?.stale(editedPaths ?? []) ?? [])
      : null;
  const processesOutside = outsideStale ? outsideStale.length > 0 : outsideStyles?.size;
  const postcss =
    postcssRelevant || processesOutside
      ? await loadAppPostcss(
          tempRoot,
          configEnv,
          logLevel,
          fallbackRequire,
          postcssOverride,
          cssAutoDiscoverRoot,
        )
      : null;
  if (postcssRelevant) {
    const graph: StylesheetGraph = postcss
      ? await processStylesheets(postcss, tempRoot, logLevel)
      : new Map();
    postcssGraph = toApplicationInputs(graph, root, tempRoot, outdir, (path) =>
      leavePrivateCopy(tempRoot, path),
    );
    const inputs = Array.from(postcssGraph.values());
    postcssDeps = new Set(inputs.flatMap(({ files }) => Array.from(files)));
    postcssDirDeps = new Set(inputs.flatMap(({ dirs }) => Array.from(dirs)));
  }
  // `*.module.scss` 는 위 sass 단계에서 `*.module.css` 가 새로 만들어지므로, 사전 walk
  // 가 본 모듈 리스트엔 빠져 있다. preprocessor 출력 경로를 재계산해 보강.
  const generatedModuleFiles = preprocessorFiles
    .map(cssPreprocessorOutputPath)
    .filter(isCssModuleFile);
  const moduleOutputs = transformCssModules(
    tempRoot,
    [...moduleFiles, ...generatedModuleFiles].map(toTemp),
    logLevel,
    { dirtyOnly: dirtyModuleSet },
  );
  await outsideStyles?.process(outsideStale, {
    copyRoot: tempRoot,
    outdir,
    postcss,
    logLevel,
    fallbackRequire,
  });
  // dev mode 가 brwoser 까지 CSS 를 도달시키도록 outdir mirror 에 사용. build mode 는
  // bundler 가 entry 의 `import "./generated.css"` 를 따라 CSS chunk 를 emit 하므로
  // 별도로 mirror 할 필요 없음 (소비자가 결정).
  // `.module.scss` 의 sass 산출물 (`*.module.css`) 은 그 자체가 CSS Modules 입력으로
  // 다시 들어가 결국 `*.module.zntc.css` 로 emit 되므로 mirror 대상에서 제외.
  const moduleInputCssPaths = new Set(
    generatedModuleFiles.map((p) => join(tempRoot, relative(root, p))),
  );
  const generatedCssAbsPaths = [
    ...sassOutputs.filter((p) => !moduleInputCssPaths.has(p)),
    ...moduleOutputs,
  ];
  return {
    tempRoot,
    sourceCopy: describePrivateCopy(root, tempRoot),
    generatedCssAbsPaths,
    sourceInputs,
    cache: { stylePipelineFiles, sourceInputs },
    postcssDeps,
    postcssDirDeps,
    postcssGraph,
    usesPostcss: postcssOverride ? postcssOverride.plugins.length > 0 : configPath !== null,
  };
}

export interface AppDevPrepareResult {
  /** Every module script of the page in document order. */
  entryPaths: string[];
  protectedInputs: string[];
  /** Set while the application is built from a private copy. */
  sourceCopy?: SourceCopy;
  /** Stylesheets from outside the application were prepared that the last bundle used as they are. */
  stylesAdopted: boolean;
}

export interface AppDevStyleUpdate {
  /**
   * Sources only the full pipeline can rebuild, because their output also feeds
   * class maps or other stylesheets. Empty when the update is complete.
   */
  pipeline: string[];
  /** Links to refresh, one message each. `null` refreshes every stylesheet. */
  hrefs: (string | null)[];
  /** A stylesheet that failed in an earlier update works again. */
  recovered: boolean;
}

/** What a rebuild changed about the stylesheets the bundler writes. */
export interface AppDevBundleCss {
  /** The page gained or lost one of them, so open pages have to load again. */
  linksChanged: boolean;
  /** Links whose contents differ from the previous result. */
  hrefs: string[];
}

export interface AppDevController {
  readonly root: string;
  readonly outdir: string;
  readonly base: string;
  prepare(dirtyPaths?: readonly string[] | null): Promise<AppDevPrepareResult>;
  /**
   * issue #3861 follow-up — drain (fs.watch) 의 CSS incremental path 가 PostCSS
   * 재실행 없이 tempRoot 만 raw root 와 동기시키기 위한 minimal sync. prepare 가
   * full pipeline (sync + PostCSS reprocess) 라 단일 CSS modify 시 전체 .css
   * reprocess 회귀. PostCSS 는 updateStyles 가 incremental 처리 — sync 만 충분.
   * dirtyPaths 가 modify 면 cpSync, delete 면 rmSync (sync flow 는 prepare 와 동일
   * invariant).
   */
  syncDirty(dirtyPaths: readonly string[]): void;
  /**
   * Bring stylesheets up to date after `changedPaths` were edited: the plain CSS
   * among them, and every stylesheet whose plugins read one of them (an inlined
   * partial, a scanned script, a design token file). Call `syncDirty` first.
   */
  updateStyles(changedPaths: readonly string[]): Promise<AppDevStyleUpdate>;
  /**
   * Publish the page again after its HTML, a public file or an asset it refers to
   * was edited. The module graph is unchanged, so its stylesheet links are kept.
   * The caller must rebuild when the returned entry differs from the served one.
   */
  updatePage(changedPaths: readonly string[]): Promise<AppDevPrepareResult>;
  afterBundle(): Promise<{
    deps: Set<string>;
    dirDeps: Set<string>;
    primaryHref: string | null;
    processed: number;
  }>;
  /**
   * Link the stylesheets the bundler wrote, and only those: they hold everything
   * the scripts import, including packages, in import order. A stylesheet linked
   * by the HTML itself is not part of this.
   *
   * `outputs` are the files of the last bundle and `sources` the stylesheets that
   * went into it. Both have to be complete, because links that are no longer
   * backed by an output are removed.
   */
  publishBundleCss(outputs: readonly string[], sources: readonly string[]): AppDevBundleCss;
  /**
   * Take on the stylesheets from outside the application that a bundle has reached: `used`
   * are part of it, and `unloadable` are those the bundler could not read. A `complete`
   * bundle also tells which broken ones are no longer used. Returns whether `prepare` has to
   * run again.
   */
  adoptStyles(used: readonly string[], unloadable: readonly string[], complete: boolean): boolean;
  /**
   * Whether an edit of `absPath` only reaches the browser when the page is
   * published again: its HTML, public files, and the images, fonts and classic
   * scripts it uses.
   */
  affectsPage(absPath: string): boolean;
  /**
   * Whether a file of the application is new, gone or different since the last call for it.
   * An event of the system alone does not tell.
   */
  hasChanged(absPath: string): boolean;
  /** The files of the application for which `hasChanged` is true now. */
  allChanged(): string[];
  /**
   * Whether `absPath` was created while the server runs and the page does not name it. If the
   * bundle imports it or a plugin reads it, the native watcher reports its changes.
   */
  isNewFile(absPath: string): boolean;
  /** Whether `absPath` is a Sass file, or a plain file one of them reads. */
  isSassInput(absPath: string): boolean;
  /** When this server began to read files. */
  readonly startedAt: number;
  /** Inputs in use that a recursive watcher on `root` does not report. */
  externalInputs(): ExternalInputs;
  isPostcssConfig(absPath: string): boolean;
  isCssOnlyChange(absPath: string): boolean;
  isSassOnlyChange(absPath: string): boolean;
  /**
   * #3801 — drain else 분기의 CSS-derived 판정 단일 소스. inline literal endsWith 가
   * `.less` 같은 미지원 확장자나 `.styl/.pcss` 누락으로 drift 하던 회귀 방지. CSS / Sass /
   * postcss config / CSS Module / Sass Module 등 native watch graph 밖이라 incremental
   * update 가 트리거되지 않는 변경을 cover.
   */
  isCssLikeChange(absPath: string): boolean;
  /** Links to refresh, or null when only the full pipeline can handle the edit. */
  rebuildScssIncremental(absPath: string): Promise<string[] | null>;
}

/**
 * dev server 의 lifecycle controller — prepare / afterBundle / HMR-related dispatch.
 * runServe 가 watch debounce 후 controller 의 각 method 를 호출. 본 함수는 closure
 * 로 cssDeps / pipelineRoot / pipelineCache 등 state 를 hold.
 */
export function createAppDevController(
  opts: AppDevControllerOptions,
  root: string,
  configEnv: ConfigEnv,
  deps: AppDevControllerDeps,
): AppDevController {
  const { fallbackRequire } = deps;
  const outdir = resolve(opts.outdir || join(root, '.zntc-dev'));
  const rawBase = opts.base ?? opts.publicPath ?? '/';
  const base = normalizeAppBase(rawBase);
  // React Fast Refresh preamble 주입 여부 — reactRefresh on + react 설치(=React 앱)일 때만.
  // buildReactRefreshPreamble 가 react 미설치면 null → 주입 스킵(비-React 앱 404 노이즈 0).
  // 1회 계산(파일 resolve/read)해 afterBundle 마다 재계산 않음. runServe 의 서빙 게이트와
  // 동일 함수·동일 appRoot 라 결정 일관.
  const reactRefreshInject =
    opts.reactRefresh === true && buildReactRefreshPreamble(opts.appRoot ?? root) != null;
  let cssDeps = new Set<string>();
  let cssDirDeps = new Set<string>();
  // issue #3847 — prepare 가 PostCSS 처리 (auto-discover 또는 override) 한 경우
  // true. afterBundle 가 그 flag 보고 runPostcssForAppDev 의 redundant PostCSS
  // pass 차단 (zero-config double-pass 해소). prepare 의 pipeline 결과로 결정.
  let preparePostcssApplied = false;
  // issue #3850 — prepare 의 postcssDeps/postcssDirDeps 보존. afterBundle 가
  // skipPostcssRun path 에서 머지 (tailwind @source 같은 dir-dep watch trigger).
  let preparePostcssDeps = new Set<string>();
  let preparePostcssDirDeps = new Set<string>();
  // Which files each stylesheet was built from, as of its last successful run.
  let stylesheetGraph: StylesheetGraph = new Map();
  // A failed run reports no inputs, so nothing tells which edit would fix it.
  // Retry these on every edit until they succeed.
  const failedStylesheets = new Set<string>();
  const failedPipelinePaths = new Set<string>();
  const outsideStyles = new OutsideStyles(root);
  // #71: sass @import reverse-dep 맵(tempRoot 기준 path). prepare(full pipeline) 와 fast-path
  // (rebuildScssIncremental) 가 갱신하고, isSassOnlyChange 가 조회해 dep 있는 파일은 fast-path
  // 박탈 → full pipeline 의 transitive 재컴파일로 dependents 까지 갱신. 세션 내내 누적.
  const sassReverseDep = new Map<string, Set<string>>();
  // Stylesheets of the last bundle by href, with a digest of their contents.
  let bundleCss = new Map<string, string>();
  // Real paths of the stylesheets that went into them.
  let bundledSources = new Set<string>();
  let pipelineRoot: string | null = null;
  // F1+F2 cache (incremental prep 에서 재사용). 구조 변화 (스타일 파일 추가/삭제) 시
  // 무효화 — `prepareAppCssPipelineRoot` 가 cache miss 일 때 자체적으로 재수집한다.
  let pipelineCache: PipelineCache | null = null;
  // HTML env (ZNTC_*) cache + warning dedupe. dev 세션 내 envDir 변경은 restartTriggers
  // 가 process 를 재시작하므로 메모이즈 안전. warning 은 같은 key 로 매 rebuild 마다
  // 출력되면 노이즈 — Set 으로 1회 limit.
  let htmlEnvCache: { mode: string; dir: string; env: Record<string, string> } | null = null;
  const warnedHtmlEnv = new Set<string>();
  let sourceInputs: string[] = [];
  let firstPrepare = true;
  const publicDir = resolvePublicDir(root, opts.publicDir);
  const startedAt = Date.now();
  const seenFiles = new SeenFiles(root, [outdir]);
  // Public files changed since they were last copied to the output directory.
  let publicStale = true;
  let publicFiles = new Set<string>();
  // Sources of everything else published next to the HTML.
  let pageInputs = new Set<string>();
  const selectExternal = createExternalInputFilter(root);
  let external: ExternalInputs = { files: new Map(), dirs: new Map() };
  let linkedStylesheets = new Set<string>();
  let preparedOptions: AppDevPrepareOptions | undefined;

  const usesPostcss = (): boolean =>
    opts.postcssOverride
      ? opts.postcssOverride.plugins.length > 0
      : findPostcssConfig(opts.cssAutoDiscoverRoot ?? root) !== null;

  const isPublicFile = (path: string): boolean => publicDir !== false && isInside(publicDir, path);
  const isExternal = (path: string): boolean => external.files.has(path) || !isInside(root, path);
  /** A stylesheet of the application that updateStyles can refresh on its own. */
  const isPlainStylesheet = (path: string): boolean =>
    isCssFile(path) && !isCssModuleFile(path) && !isExternal(path);

  // Sass and the native page builder name files in the private tree.
  const toPrivate = (path: string): string =>
    pipelineRoot && isInside(root, path) ? join(pipelineRoot, relative(root, path)) : path;
  const fromPrivate = (path: string): string => {
    if (!pipelineRoot) return path;
    if (isInside(pipelineRoot, path)) return join(root, relative(pipelineRoot, path));
    return leavePrivateCopy(pipelineRoot, path);
  };

  function publishPage(options: AppDevPrepareOptions): ReturnType<typeof prepareAppDevSync> {
    const linked: string[] = [];
    const inputs: string[] = [];
    const copied: string[] = [];
    const prepared = prepareAppDevSync({
      ...options,
      _linkedStylesheets: linked,
      _pageInputs: inputs,
      _publicFiles: copied,
    });
    linkedStylesheets = new Set(linked);
    pageInputs = new Set(inputs.map(fromPrivate));
    if (options._copyPublic) publicFiles = new Set(copied);
    return prepared;
  }

  // Publishing only adds files. Remove the copies of deleted public files first,
  // because the page may now use one of their names for something else.
  function removeDeletedPublicFiles(): void {
    if (publicDir === false) return;
    for (const name of publicFiles) {
      if (isFile(join(publicDir, name))) continue;
      publicFiles.delete(name);
      const copy = join(outdir, name);
      rmSync(copy, { force: true });
      try {
        for (let dir = dirname(copy); dir !== outdir; dir = dirname(dir)) rmdirSync(dir);
      } catch {
        // Something else still lives in that directory.
      }
    }
  }

  /** The Sass file that generates `cssPath`, if any. */
  const sassSourceOf = (cssPath: string): string | undefined =>
    Array.from(CSS_PREPROCESSOR_EXTENSIONS, (ext) => cssPath.replace(/\.css$/, ext)).find((path) =>
      existsSync(path),
    );

  /** Whether the HTML itself links the stylesheet. */
  const isLinked = (cssPath: string): boolean => linkedStylesheets.has(relative(root, cssPath));

  /**
   * Links that show an edit of `cssPath`. None when only the bundle contains it,
   * which reports its own stylesheet once it is rebuilt. Anything else is reached
   * in a way we do not know, and a link the page does not have reloads it.
   */
  const linksShowing = (cssPath: string): string[] =>
    !isLinked(cssPath) && bundledSources.has(realPathOr(cssPath))
      ? []
      : [joinUrl(base, relative(root, cssPath).replaceAll(sep, '/'))];

  async function publishStyles(
    stylesheets: readonly StylesheetUpdate[] | null,
  ): Promise<AppDevPostcssResult> {
    const result = await runPostcssForAppDev({
      linkedStylesheets,
      root,
      protectedInputs: sourceInputs.length > 0 ? sourceInputs : undefined,
      allowOverwrite: opts.allowOverwrite,
      outdir,
      configEnv,
      logLevel: opts.logLevel,
      base,
      stylesheets,
      fallbackRequire,
      // RFC #3833 v3 D1a'' Phase 2: prepare 와 동일 override 를 전달.
      postcssOverride: opts.postcssOverride ?? null,
      // issue #3847: prepare 가 PostCSS 처리한 경우 redundant pass 차단 (zero-config
      // double-pass + caller-pre-warm 모두). issue #3861 follow-up — 특정 stylesheet 를
      // 지정하면 그것만 reprocess, 지정이 없을 때만 (initial / full mirror cycle) skip.
      skipPostcssRun: preparePostcssApplied && !stylesheets,
      // issue #3847 — mirror 의 source 가 prepare 의 tempRoot (PostCSS 처리됨)
      sourceRoot: pipelineRoot ?? root,
      // issue #3857 — auto-discover path 의 search base forward
      cssAutoDiscoverRoot: opts.cssAutoDiscoverRoot ?? null,
    });
    // A copied source would undo the URL rewrites performed by prepare.
    // Reuse the updated private PostCSS tree without replacing live HTML.
    if (
      preparedOptions &&
      // A linked stylesheet contains the files it imports.
      result.updated.some((path) => isLinked(path) || pageInputs.has(path))
    ) {
      publishPage({ ...preparedOptions, clean: false, _stylesOnly: true });
    }
    for (const [path, inputs] of result.graph) stylesheetGraph.set(path, inputs);
    cssDeps = result.deps;
    cssDirDeps = result.dirDeps;
    // issue #3850 — skipPostcssRun path 의 result.dirDeps 가 빈 set 라
    // tailwind @source 같은 dir-dep watch trigger 누락. prepare 의 결과를
    // 머지 (preparePostcssDeps/Dirs) — controller 의 cssDeps/cssDirDeps 가
    // 양쪽 source 의 union 으로 watch 정합.
    if (preparePostcssApplied) {
      for (const d of preparePostcssDeps) cssDeps.add(d);
      for (const d of preparePostcssDirDeps) cssDirDeps.add(d);
    }
    return result;
  }

  const controller: AppDevController = {
    root,
    outdir,
    base,
    async prepare(editedPaths = null) {
      if (!editedPaths || editedPaths.some(isPublicFile)) publicStale = true;
      // An earlier failure left its files unprocessed in the private tree.
      const dirtyPaths = editedPaths && [...new Set([...editedPaths, ...failedPipelinePaths])];
      const reuseRoot = pipelineRoot && dirtyPaths != null;
      if (pipelineRoot && !reuseRoot) {
        cleanupPostcssTempRoot(pipelineRoot);
        pipelineRoot = null;
        pipelineCache = null;
        // #71: 새 tempRoot 가 mkdtemp 되므로 이전 tempRoot 기준의 reverse-dep 키는 모두 dead.
        // 정리하지 않으면 prepare(null) 가 반복될 때 누적된다(현재 watch 는 단일 tempRoot 라 무해하나
        // 방어적으로 clear — code-review max).
        sassReverseDep.clear();
      }
      // 구조 변화 — 새 .scss/.module.css 가 추가됐거나 삭제됐을 가능성. cache 무효화.
      if (
        reuseRoot &&
        dirtyPaths &&
        dirtyPaths.some((p) => isCssPreprocessorFile(p) || isCssModuleFile(p))
      ) {
        pipelineCache = null;
      }
      // RFC #3833 v3 D1a'' Phase 2: build path (runAppBuild) 와 동일하게 caller
      // (runAppDev) 의 explicit `css({postcss:{...override}})` 를 prepare 의
      // PostCSS 단계에 전달. dev/build divergence 해소.
      const postcssOverride = opts.postcssOverride ?? null;
      // issue #3857 — controller 가 cssAutoDiscoverRoot 도 prepare 로 forward.
      const cssAutoDiscoverRoot = opts.cssAutoDiscoverRoot ?? null;
      for (const path of dirtyPaths ?? []) failedPipelinePaths.add(path);
      const pipeline = await prepareAppCssPipelineRoot(
        root,
        outdir,
        configEnv,
        opts.logLevel,
        'dev',
        deps,
        reuseRoot
          ? {
              existingTempRoot: pipelineRoot,
              dirtyPaths,
              cache: pipelineCache,
              sassReverseDep,
              postcssOverride,
              cssAutoDiscoverRoot,
              outsideStyles,
            }
          : { sassReverseDep, postcssOverride, cssAutoDiscoverRoot, outsideStyles },
      );
      failedPipelinePaths.clear();
      if (pipeline?.postcssGraph) {
        // Every stylesheet was processed again, including those that had failed.
        stylesheetGraph = pipeline.postcssGraph;
        failedStylesheets.clear();
      }
      pipelineRoot = pipeline?.tempRoot ?? null;
      pipelineCache = pipeline?.cache ?? null;
      // issue #3847 — pipeline truthy = prepareAppCssPipelineRoot 진입 →
      // processStylesheets 호출됨 (override 또는 자동발견 어느 path 든 PostCSS
      // 처리 가능). afterBundle 가 redundant pass 차단할 수 있도록 flag set.
      preparePostcssApplied = !!pipeline;
      // issue #3850 — prepare result 의 postcssDeps/postcssDirDeps 보존.
      // afterBundle skipPostcssRun path 가 watch trigger 정합 위해 사용.
      // **carry-over (review #1)**: pipeline.postcssDeps 가 undefined 면
      // PostCSS 호출 skip (incremental + non-CSS dirty) — 이전 prep 의 dirDeps
      // 보존. defined 면 새 값으로 overwrite.
      if (pipeline?.postcssDeps !== undefined) {
        preparePostcssDeps = pipeline.postcssDeps;
      }
      if (pipeline?.postcssDirDeps !== undefined) {
        preparePostcssDirDeps = pipeline.postcssDirDeps;
      }
      const prepareRoot = pipelineRoot ?? root;
      const envDir = opts.envDir ? resolve(opts.envDir) : prepareRoot;
      sourceInputs = [
        ...(opts._configInputs ?? []),
        ...(pipeline?.sourceInputs ?? collectAppFiles(root, { skipDir: outdir })),
        ...preparePostcssDeps,
        join(root, opts.entryHtml ?? 'index.html'),
      ];
      const cssFiles = pipeline?.generatedCssAbsPaths ?? [];
      const cssRels = cssFiles.map((file) => relative(prepareRoot, file));
      // Check later CSS and bundle destinations before replacing HTML. The
      // initial prepare does not yet have a graph, so include original inputs.
      const bundleNames = ['index.html', 'bundle.js', `${APP_DEV_BUNDLE_CSS}.css`];
      const outputNames = new Set([...bundleNames, ...cssRels]);
      for (const path of sourceInputs) {
        const rel = relative(root, path);
        if (isCssFile(path) && !rel.startsWith('..')) outputNames.add(rel);
      }
      validateOutputArtifacts(
        Array.from(outputNames, (path) => ({ path, contents: new Uint8Array() })),
        { entryPoints: sourceInputs, outdir, allowOverwrite: opts.allowOverwrite },
      );
      const options: AppDevPrepareOptions = {
        root: prepareRoot,
        _configInputs: sourceInputs,
        allowOverwrite: opts.allowOverwrite,
        clean: firstPrepare && opts.clean,
        outdir,
        entryHtml: opts.entryHtml ?? 'index.html',
        publicDir,
        base: rawBase,
        mode: configEnv.mode,
        envDir,
        _envValues: opts._envValues,
        envPrefixes: opts.envPrefixes ? Array.from(opts.envPrefixes) : undefined,
        _sourceCopy: pipelineRoot ? describePrivateCopy(root, pipelineRoot) : undefined,
      };
      if (publicStale) removeDeletedPublicFiles();
      const prepared = publishPage({ ...options, _copyPublic: publicStale });
      publicStale = false;
      preparedOptions = options;
      firstPrepare = false;
      // The page itself links one. It was published as it is.
      const context = { copyRoot: pipelineRoot, usesPostcss: usesPostcss() };
      if (outsideStyles.adopt(pageInputs, context)) return controller.prepare([]);
      const htmlEnv =
        opts._htmlEnv ??
        (htmlEnvCache && htmlEnvCache.mode === configEnv.mode && htmlEnvCache.dir === envDir
          ? htmlEnvCache.env
          : (htmlEnvCache = {
              mode: configEnv.mode,
              dir: envDir,
              env: loadEnv(configEnv.mode, envDir, ['ZNTC_']),
            }).env);
      const { warnings: htmlWarnings } = applyHtmlEnvTokens(outdir, htmlEnv);
      if (opts.logLevel !== 'silent') {
        for (const w of htmlWarnings) {
          if (warnedHtmlEnv.has(w)) continue;
          warnedHtmlEnv.add(w);
          console.error(`[html-env] ${w}`);
        }
      }
      injectAppDevHmrClient(outdir);
      // React Fast Refresh preamble — 앱 번들보다 먼저 실행되도록 첫 <script> 앞에 주입.
      // prepareAppDevSync 가 HTML 을 매 cycle 덮어쓰므로 HMR client 와 똑같이 매번 재주입.
      if (reactRefreshInject) injectAppDevReactRefreshPreamble(outdir);
      // The page was written anew, while the last bundle is still the current one.
      injectAppDevCssLinks(outdir, Array.from(bundleCss.keys()));
      // The HTML can link generated CSS by name, so copy it next to the page. Only
      // needed when a Sass file or a CSS Module changed.
      if (pipeline && pipeline.generatedCssAbsPaths.length > 0 && pipelineRoot) {
        const sassOrModuleDirty =
          !reuseRoot ||
          (dirtyPaths !== null &&
            dirtyPaths.some((p) => isCssPreprocessorFile(p) || isCssModuleFile(p)));
        const rels = cssRels;
        if (sassOrModuleDirty) {
          writeOutputArtifacts(
            cssFiles
              .map((file, i) => ({ path: rels[i]!, contents: readFileSync(file) }))
              .filter((file) => !linkedStylesheets.has(file.path)),
            {
              entryPoints: [...sourceInputs, ...cssFiles],
              outdir,
              allowOverwrite: opts.allowOverwrite,
            },
          );
        }
      }
      return {
        ...prepared,
        protectedInputs: sourceInputs,
        sourceCopy: options._sourceCopy as SourceCopy | undefined,
        stylesAdopted: outsideStyles.takeAdopted(),
      };
    },
    syncDirty(dirtyPaths) {
      // issue #3861 follow-up — drain CSS incremental 의 PostCSS 재실행 회피.
      // prepare 의 syncDirtyFilesIntoTempRoot 와 동일 logic, PostCSS skip.
      // pipelineRoot 가 null (prepare 미경유) 시 noop — 그 경우 drain 의
      // updateStyles 의 mirror 만으로 충분.
      if (!pipelineRoot) return;
      // updateStyles writes the stylesheets it handles itself. Copying the source
      // first would let the bundler publish it unprocessed in between.
      syncDirtyFilesIntoTempRoot(
        root,
        pipelineRoot,
        dirtyPaths.filter((path) => !isPlainStylesheet(path) || !existsSync(path)),
      );
    },
    async updateStyles(changedPaths) {
      const outside = outsideStyles.stale(changedPaths);
      if (failedPipelinePaths.size > 0 || outsideStyles.isIncomplete) {
        return { pipeline: [...failedPipelinePaths, ...outside], hrefs: [], recovered: false };
      }
      const edited = changedPaths.filter(isPlainStylesheet);
      const retried = Array.from(failedStylesheets);
      const direct = new Set([...edited, ...retried]);
      const stylesheets: StylesheetUpdate[] = [];
      const pipeline: string[] = [];
      const stale = new Set([
        ...direct,
        ...findDependentStylesheets(stylesheetGraph, changedPaths),
      ]);
      // Compiling Sass can fail as well, so note all of them before starting.
      for (const path of stale) failedStylesheets.add(path);
      for (const path of stale) {
        const sass = sassSourceOf(path);
        if (!sass && !existsSync(path)) {
          stylesheetGraph.delete(path);
          failedStylesheets.delete(path);
          continue;
        }
        // Generated CSS exists only in the private tree, which holds processed
        // output between full runs, so a stylesheet cannot be inlined from there.
        const inputs = stylesheetGraph.get(path)?.files ?? [];
        const generatedInput = Array.from(inputs).some(
          (dep) => dep !== path && isCssFile(dep) && !existsSync(dep) && sassSourceOf(dep),
        );
        if (generatedInput) {
          pipeline.push(sass ?? path);
          continue;
        }
        const onlyIfChanged = !direct.has(path);
        if (sass && pipelineRoot) {
          const copy = join(pipelineRoot, relative(root, sass));
          const compiler = loadSassCompiler(root, fallbackRequire);
          const contents = compileSassFile(compiler, copy, pipelineRoot).css;
          stylesheets.push({ path, contents, onlyIfChanged });
        } else {
          stylesheets.push({ path, onlyIfChanged });
        }
      }
      if (pipeline.length > 0) return { pipeline, hrefs: [], recovered: false };

      const outsideRecovered = outsideStyles.hasFailed(outside);
      if (outside.length > 0 && pipelineRoot) {
        // The bundler watches the results, and shows them once it has rebuilt.
        const { logLevel, postcssOverride, cssAutoDiscoverRoot } = opts;
        await outsideStyles.process(outside, {
          copyRoot: pipelineRoot,
          outdir,
          postcss: await loadAppPostcss(
            pipelineRoot,
            configEnv,
            logLevel,
            fallbackRequire,
            postcssOverride,
            cssAutoDiscoverRoot,
          ),
          logLevel,
          fallbackRequire,
        });
      }
      const linkedOutside = outside.some((path) => pageInputs.has(path));
      if (linkedOutside && preparedOptions) {
        publishPage({ ...preparedOptions, clean: false, _stylesOnly: true });
      }
      // Nothing is left to process when the only change removed a stylesheet, but
      // the page still has to drop its rules.
      const updated = stylesheets.length > 0 ? (await publishStyles(stylesheets)).updated : [];
      failedStylesheets.clear();

      const recovered = retried.length > 0 || outsideRecovered;
      // A CSS Module also defines the class names its importers use.
      const modules = updated.filter(isCssModuleFile);
      if (modules.length > 0) {
        return {
          pipeline: modules.map((path) => sassSourceOf(path) ?? path),
          hrefs: [],
          recovered,
        };
      }
      if (linkedOutside || edited.some((path) => !isLinked(path) && pageInputs.has(path))) {
        return { pipeline, hrefs: [null], recovered };
      }
      const dependents = updated.filter((path) => !edited.includes(path));
      // Refresh everything when a rebuilt stylesheet reaches the page in a way we
      // do not know. Scripts are edited too often to reload the page for that.
      if (dependents.some((path) => !isLinked(path) && linksShowing(path).length > 0)) {
        return { pipeline, hrefs: [null], recovered };
      }
      // An edited partial usually has no link of its own. The stylesheets that
      // include it are refreshed instead.
      const shown = dependents.length > 0 ? [...dependents, ...edited.filter(isLinked)] : edited;
      return { pipeline, hrefs: shown.flatMap(linksShowing), recovered };
    },
    async updatePage(changedPaths) {
      const prepared = await controller.prepare(changedPaths);
      await publishStyles(null);
      return prepared;
    },
    async afterBundle() {
      const result = await publishStyles(null);
      return { ...result, deps: cssDeps, dirDeps: cssDirDeps };
    },
    publishBundleCss(outputs, sources) {
      const next = new Map<string, string>();
      for (const output of outputs) {
        // The bundler writes these to the top of the output directory.
        const name = basename(output);
        if (!name.startsWith(APP_DEV_BUNDLE_CSS) || !isCssFile(name)) continue;
        const contents = readFileSync(join(outdir, name));
        next.set(joinUrl(base, name), createHash('sha1').update(contents).digest('hex'));
      }
      const previous = bundleCss;
      bundleCss = next;
      bundledSources = new Set(sources.map((path) => realPathOr(fromPrivate(path))));
      const hrefs = Array.from(next.keys());
      const linksChanged =
        hrefs.length !== previous.size || hrefs.some((href) => !previous.has(href));
      if (linksChanged) {
        injectAppDevCssLinks(outdir, hrefs);
        pruneAppDevCssLinks(outdir, new Set(hrefs));
      }
      return {
        linksChanged,
        hrefs: hrefs.filter((href) => previous.has(href) && previous.get(href) !== next.get(href)),
      };
    },
    adoptStyles(used, unloadable, complete) {
      const released = complete && outsideStyles.release(used, pipelineRoot);
      // A plugin may have loaded Sass or a CSS Module, which is then none of our business.
      const plain = used.filter((path) => isCssFile(path) && !isCssModuleFile(path));
      const context = { copyRoot: pipelineRoot, usesPostcss: usesPostcss() };
      return outsideStyles.adopt([...plain, ...unloadable], context) || released;
    },
    affectsPage(absPath) {
      if (isPublicFile(absPath)) return true;
      // Linked stylesheets inside the application are replaced without a reload.
      if (isExternal(absPath)) return pageInputs.has(absPath) && !outsideStyles.has(absPath);
      if (controller.isCssLikeChange(absPath)) return false;
      return pageInputs.has(absPath) || !/\.[cm]?[jt]sx?$/.test(absPath);
    },
    hasChanged(absPath) {
      return seenFiles.changed(absPath);
    },
    allChanged() {
      return seenFiles.allChanged();
    },
    isNewFile(absPath) {
      // A page can have asked in vain for a public file, or for one that its HTML names.
      if (isPublicFile(absPath) || isExternal(absPath) || pageInputs.has(absPath)) return false;
      // Also one that is gone again, like the file an editor writes before it replaces another.
      if (!seenFiles.wasThereAtFirst(absPath)) return true;
      const created = statSync(absPath, { throwIfNoEntry: false })?.birthtimeMs ?? 0;
      return created > startedAt;
    },
    isSassInput(absPath) {
      if (sassReverseDep.has(toPrivate(absPath))) return true;
      return isCssPreprocessorFile(absPath) && !isExternal(absPath);
    },
    startedAt,
    externalInputs() {
      const graph = Array.from(stylesheetGraph.values());
      const config = findPostcssConfig(opts.cssAutoDiscoverRoot ?? root);
      external = {
        files: selectExternal([
          ...pageInputs,
          ...outsideStyles.inputs().files,
          ...Array.from(sassReverseDep.keys(), fromPrivate),
          ...graph.flatMap(({ files }) => Array.from(files)),
          ...(config && !opts.postcssOverride ? [config] : []),
        ]),
        dirs: selectExternal([
          ...outsideStyles.inputs().dirs,
          ...graph.flatMap(({ dirs }) => Array.from(dirs)),
          ...(publicDir === false ? [] : [publicDir]),
        ]),
      };
      return external;
    },
    isPostcssConfig(absPath) {
      return isPostcssConfigFile(absPath);
    },
    isCssLikeChange(absPath) {
      // #3801 — 단일 진실 소스. isCssFile (.css 만) / isCssPreprocessorFile (.scss/.sass)
      // / isCssModuleFile (*.module.css) / isCssModulePreprocessorFile (*.module.scss/.sass)
      // / postcss config 모두 cover. .less / .styl / .pcss 같이 코드베이스 미지원 확장자는
      // 명시적으로 false — 사용자가 third-party plugin 으로 처리해도 native watch 의 graph
      // 안에 있으면 자동 trigger 됨, graph 밖이면 별도 issue.
      if (isPostcssConfigFile(absPath)) return true;
      if (isCssFile(absPath) || isCssPreprocessorFile(absPath)) return true;
      if (isCssModuleFile(absPath) || isCssModulePreprocessorFile(absPath)) return true;
      return false;
    },
    isCssOnlyChange(absPath) {
      // The class names of a module reach its importers through the bundler.
      if (outsideStyles.has(absPath)) return true;
      // CSS Modules 는 class 이름 매핑이 변할 수 있어 JS proxy 도 같이 재생성 필요 →
      // CSS-only HMR 로 갈음할 수 없고 full reload 가 안전한 기본값. Sass module
      // variant (`*.module.scss/.sass`) 도 같은 이유로 제외.
      if (isCssModuleFile(absPath) || isCssModulePreprocessorFile(absPath)) return false;
      if (isCssFile(absPath) || isCssPreprocessorFile(absPath)) return true;
      if (cssDeps.has(absPath)) return true;
      for (const dir of cssDirDeps) {
        if (absPath === dir || absPath.startsWith(`${dir}${sep}`)) return true;
      }
      return false;
    },
    isSassOnlyChange(absPath) {
      // Sass fast-path 자격 — non-module `.scss/.sass` 단일 변경.
      if (!isCssPreprocessorFile(absPath) || isCssModulePreprocessorFile(absPath)) return false;
      // #71: 다른 root scss 가 @import 하는 파일(reverse-dep 보유)은 fast-path 박탈 — 단일 파일만
      // 재컴파일하면 그것을 쓰는 root scss 가 stale 로 남는다. full pipeline 의 transitive 재컴파일로
      // dependents 까지 갱신하도록 false 반환. (reverseDep 은 tempRoot 기준이라 toTemp 로 조회.)
      return !isExternal(absPath) && !(pipelineRoot && sassReverseDep.has(toPrivate(absPath)));
    },
    async rebuildScssIncremental(absPath) {
      // pipelineRoot 가 없으면 fast-path 진입 못함 (full reload 로 fallback).
      if (!pipelineRoot) return null;
      // PostCSS 가 켜져 있으면 fast-path 가 부정확한 결과 (Tailwind/autoprefixer 등이
      // skip 됨) — full reload 로 fallback.
      if (usesPostcss()) return null;
      // 직전 full pipeline 이 실패했으면 그 파일들까지 함께 다시 처리해야 한다.
      if (failedPipelinePaths.size > 0) return null;
      const srcTemp = join(pipelineRoot, relative(root, absPath));
      syncDirtyFilesIntoTempRoot(root, pipelineRoot, [absPath]);
      const sass = loadSassCompiler(root, fallbackRequire);
      const result = compileSassFile(sass, srcTemp, pipelineRoot);
      // #71: 이 파일이 새로 @import 하게 된 partial 을 reverse-dep 에 반영 — 다음 그 partial 변경
      // 시 fast-path 박탈되어 이 root 가 재컴파일된다.
      if (result.loadedUrls) {
        const copyRoot = pipelineRoot;
        recordSassReverseDep(sassReverseDep, srcTemp, result.loadedUrls, (path) =>
          leavePrivateCopy(copyRoot, path),
        );
      }
      const cssTempPath = cssPreprocessorOutputPath(srcTemp);
      // 컴파일된 CSS 도 outdir 에 mirror 해서 dev server 가 서빙 가능하게.
      const cssRel = relative(pipelineRoot, cssTempPath);
      const contents = Buffer.from(result.css);
      writeOutputArtifacts(
        [{ path: cssRel, contents }],
        { entryPoints: [...sourceInputs, absPath], outdir, allowOverwrite: opts.allowOverwrite },
        'bundle.js',
        [],
        undefined,
        [{ root: pipelineRoot, dest: cssTempPath, contents }],
      );
      return linksShowing(join(root, cssRel));
    },
  };
  return controller;
}
