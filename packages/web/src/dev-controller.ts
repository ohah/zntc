import { existsSync, readFileSync, realpathSync, rmdirSync, rmSync, statSync } from 'node:fs';
import { basename, dirname, join, relative, resolve, sep } from 'node:path';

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
  APP_DEV_BUNDLE_CSS,
  injectAppDevCssLinks,
  injectAppDevHmrClient,
  pruneAppDevCssLinks,
  injectAppDevReactRefreshPreamble,
} from './inject.ts';
import { buildReactRefreshPreamble } from './react-refresh-preamble.ts';
import { SeenFiles, version } from './seen-files.ts';
import { isCssModuleFile } from './style/css-modules.ts';
import {
  findDependentStylesheets,
  isInside,
  type StylesheetGraph,
  toApplicationInputs,
} from './style/dependencies.ts';
import { collectAppFiles, type NodeRequire } from './style/loader.ts';
import { isFile, OutsideStyles } from './style/outside.ts';
import { type PreparedStylesheet, prepareStylesheets } from './style/pipeline.ts';
import {
  findPostcssConfig,
  isCssFile,
  isPostcssConfigFile,
  loadAppPostcss,
  type LoadedPostcss,
  type PostcssOverride,
} from './style/postcss.ts';
import { PreparedStyles, type PreparedStylesPlace } from './style/prepared.ts';
import {
  compiledCssPath,
  isCssModulePreprocessorFile,
  isCssPreprocessorFile,
  sassNamesOf,
  sassSourceOf,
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
   *  추출해 controller 에 전달. build path 와 dev path 의 PostCSS plugin set 일치
   *  (dev/build divergence 해소). */
  postcssOverride?: PostcssOverride | null;
  /** issue #3857 — css({root}) 단독 명시 시 findPostcssConfig search base.
   *  controller 가 prepareAppStyles 의 cssAutoDiscoverRoot 옵션으로 forward. monorepo edge (app 이 sub-package, postcss.config 가 monorepo root). */
  cssAutoDiscoverRoot?: string | null;
}

export interface AppDevControllerDeps {
  /** dev/build 의 NAPI sync wrapper — core 가 이미 세션에서 init 됐다고 가정. */
  fallbackRequire: NodeRequire;
}

export interface PrepareAppStylesOptions {
  /** Earlier results to bring up to date after an edit of `dirtyPaths`. */
  previous?: PreparedStyles | null;
  dirtyPaths?: readonly string[] | null;
  /** sass @import reverse-dep 맵: dep → 그 dep 을 import 한 파일들. dev 세션이 소유하고 prep 마다
   *  갱신/조회한다. dirty 한 sass 가 다른 root scss 의 dep 이면 그 root 도 재컴파일 대상에 transitive
   *  추가 — partial(`_x.scss`) 변경 시 stale CSS 방지 (#71). */
  sassReverseDep?: Map<string, Set<string>> | null;
  /** caller-side pre-warm 으로 전달되는 PostCSS override (RFC #3833 v3 D1a''). 사용자
   *  explicit `plugins: [css({ postcss: {...override} })]` 의 옵션을 runAppBuild 가
   *  추출해 전달. truthy + plugins.length>0 면 자동 발견 skip 후 override 직접 사용.
   *  sync dispatcher × async onLoad 충돌 회피용 path. */
  postcssOverride?: PostcssOverride | null;
  /** issue #3857 — css({root}) 단독 명시 (postcss override 없이) 시 root 가
   *  auto-discover path 의 findPostcssConfig 시작 base 로 사용되게 caller 가
   *  전달. monorepo edge: app 이 sub-package, postcss.config 가 monorepo root.
   *  미지정 시 root 인자 사용 — 기존 동작 유지. */
  cssAutoDiscoverRoot?: string | null;
  /** Stylesheets from outside the application to process as well. */
  outsideStyles?: OutsideStyles;
}

export interface AppStyles {
  prepared: PreparedStyles;
  /** For the bundler. */
  place: PreparedStylesPlace;
  /** The files of the application by their real paths. No output may replace one. */
  sources: string[];
  /** Everything else that a build may read. */
  inputs: string[];
  /** The CSS that Sass files and CSS Modules of the application turn into. */
  generated: string[];
  /** What the plugins of PostCSS read for each stylesheet, unless none was processed. */
  postcssGraph?: StylesheetGraph;
  /** Whether `postcssGraph` has every stylesheet of the application. */
  isComplete: boolean;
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

/**
 * Public files are served as they are. A relative path is below the application.
 */
export function resolvePublicDir(root: string, publicDir?: string | false): string | false {
  return publicDir === false ? false : resolve(root, publicDir ?? 'public');
}

/** The files below `root` by their real paths. The walk has not followed any link. */
function realPathsOf(root: string, files: readonly string[]): string[] {
  const given = resolve(root);
  const real = realpathSync(given);
  return files.map((path) => (real === given ? path : real + path.slice(given.length)));
}

/** What `inputs` has besides `files`: plugins that look for class names report every script. */
function otherInputs(files: readonly string[], inputs: readonly string[]): string[] {
  const known = new Set(files);
  return [...new Set(inputs)].filter((path) => !known.has(path));
}

const readBy = (graph: StylesheetGraph): string[] =>
  Array.from(graph.values()).flatMap(({ files }) => Array.from(files));

/** Directories of the application that hold output or packages rather than its sources. */
function generatedDirs(root: string, outdir: string): string[] {
  const names = ['node_modules', '.git', 'dist', '.zntc-dev'];
  return [resolve(outdir), ...names.map((name) => resolve(root, name))];
}

/** #71: 한 파일이 읽은 전이 @import(자기 자신 포함)로 reverse-dep 맵(dep → 그것을 import 한
 *  파일들)을 갱신. self 제외. dep 맵은 누적 — 삭제된 import 의 stale entry 는 과잉 재컴파일(느릴 뿐
 *  correctness 안전)이라 정리하지 않는다. */
export function recordSassReverseDep(
  reverseDep: Map<string, Set<string>>,
  file: string,
  inputs: Iterable<string>,
): void {
  for (const dep of inputs) {
    if (dep === file) continue;
    let set = reverseDep.get(dep);
    if (!set) {
      set = new Set();
      reverseDep.set(dep, set);
    }
    set.add(file);
  }
}

/** `paths` and every Sass file that reads one of them, directly or not. */
function withSassDependents(
  paths: Iterable<string>,
  reverseDep: ReadonlyMap<string, ReadonlySet<string>> | null,
): Set<string> {
  const all = new Set(paths);
  // Grows while it is read.
  for (const path of all) for (const dependent of reverseDep?.get(path) ?? []) all.add(dependent);
  return all;
}

/**
 * Prepare the stylesheets that the bundler cannot read as they are: Sass, CSS Modules, and with
 * PostCSS every stylesheet. Returns null for an application that has none of that.
 *
 * With `previous` only what an edit of `dirtyPaths` changes is prepared again.
 */
export async function prepareAppStyles(
  root: string,
  outdir: string,
  configEnv: ConfigEnv,
  logLevel: string | undefined,
  phase: string,
  { fallbackRequire }: AppDevControllerDeps,
  options: PrepareAppStylesOptions = {},
): Promise<AppStyles | null> {
  const {
    previous = null,
    dirtyPaths = null,
    sassReverseDep = null,
    postcssOverride = null,
    cssAutoDiscoverRoot = null,
    outsideStyles,
  } = options;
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
  const links: string[] = [];
  const files = collectAppFiles(root, { skipDirs: generatedDirs(root, outdir), links });
  const compiled = files.filter((path) => isCssPreprocessorFile(path) || isCssModuleFile(path));
  if (!configPath && compiled.length === 0 && !postcssOverride && !outsideStyles?.size) {
    for (const source of previous?.sources() ?? []) previous?.drop(source);
    return null;
  }

  const prepared = previous ?? new PreparedStyles(root, phase);
  const isNew = (path: string): boolean =>
    !prepared.has(path) ||
    (isCssPreprocessorFile(path) && !prepared.names(path).includes(compiledCssPath(path)));
  // A first run prepares everything, and so does one after a change of the configuration.
  const isUpdate = previous !== null && dirtyPaths !== null;
  const hasConfig = dirtyPaths?.some(isPostcssConfigFile) ?? false;
  const isRelevant =
    !isUpdate ||
    hasConfig ||
    dirtyPaths.some((path) => isCssFile(path) || isCssPreprocessorFile(path)) ||
    compiled.some(isNew);
  // Any plugin may read any stylesheet.
  const everything =
    !isUpdate || hasConfig || (isRelevant && (configPath !== null || postcssOverride !== null));
  const outsideStale = isUpdate && !hasConfig ? (outsideStyles?.stale(dirtyPaths) ?? []) : null;
  const processesOutside = outsideStale ? outsideStale.length > 0 : outsideStyles?.size;

  try {
    const postcss =
      isRelevant || processesOutside
        ? await loadAppPostcss(
            root,
            configEnv,
            logLevel,
            fallbackRequire,
            postcssOverride,
            cssAutoDiscoverRoot,
          )
        : null;
    const plain = files.filter((path) => isCssFile(path) && !isCssModuleFile(path));
    const sources = postcss ? [...compiled, ...plain] : compiled;
    const stale = withSassDependents(dirtyPaths ?? [], sassReverseDep);
    const targets = everything
      ? sources
      : sources.filter((path) => stale.has(path) || (isRelevant && isNew(path)));
    const made = isRelevant
      ? await prepareStylesheets(targets, { root, postcss, logLevel, fallbackRequire })
      : [];

    const kept = new Set(everything ? sources : [...compiled, ...plain]);
    for (const source of prepared.sources()) {
      if (!kept.has(source) && !outsideStyles?.has(source)) prepared.drop(source);
    }
    const postcssGraph: StylesheetGraph = new Map();
    for (const { source, name, files: contents, sassInputs, inputs } of made) {
      prepared.replace(source, contents);
      if (postcss) postcssGraph.set(name, toApplicationInputs(inputs, root, outdir));
      if (sassReverseDep) {
        const read = toApplicationInputs(
          { files: new Set(sassInputs), dirs: new Set() },
          root,
          outdir,
        );
        recordSassReverseDep(sassReverseDep, source, read.files);
      }
    }
    await outsideStyles?.process(outsideStale, {
      root,
      prepared,
      outdir,
      postcss,
      logLevel,
      fallbackRequire,
    });
    const usesPostcss = postcssOverride ? postcssOverride.plugins.length > 0 : configPath !== null;
    return {
      prepared,
      place: prepared.describe(usesPostcss),
      sources: realPathsOf(root, files),
      inputs: otherInputs(files, [
        ...links,
        ...(configPath ? [configPath] : []),
        ...(outsideStyles?.inputs().files ?? []),
        ...readBy(postcssGraph),
      ]),
      // `card.module.css` is what the generated `card.module.zntc.css` is made of.
      generated: compiled.flatMap((source) =>
        prepared.names(source).filter((name) => isCssFile(name) && !isCssModuleFile(name)),
      ),
      postcssGraph: isRelevant ? postcssGraph : undefined,
      isComplete: everything,
      usesPostcss,
    };
  } catch (error) {
    if (!previous) prepared.dispose();
    throw error;
  }
}

export interface AppDevPrepareResult {
  /** Every module script of the page in document order. */
  entryPaths: string[];
  protectedInputs: string[];
  /** Real paths of the files of the application, which no output may replace either. */
  sources: string[];
  /** Where the bundler finds the prepared stylesheets, if there are any. */
  preparedStyles?: PreparedStylesPlace;
  /** The bundler has to start over, because it used stylesheets as they are that have results now. */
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
  /** The set of links changed. After a source edit the page has to load again. */
  linksChanged: boolean;
  /** Links whose contents differ from the previous result. */
  hrefs: string[];
  /** Changed links owned by a dynamic import. Some tabs may never load them. */
  lazyHrefs?: ReadonlySet<string>;
}

export interface AppDevController {
  readonly root: string;
  readonly outdir: string;
  readonly base: string;
  prepare(dirtyPaths?: readonly string[] | null): Promise<AppDevPrepareResult>;
  /**
   * Bring stylesheets up to date after `changedPaths` were edited: the plain CSS
   * among them, and every stylesheet whose plugins read one of them (an inlined
   * partial, a scanned script, a design token file).
   */
  updateStyles(changedPaths: readonly string[]): Promise<AppDevStyleUpdate>;
  /**
   * Publish the page again after its HTML, a public file or an asset it refers to
   * was edited. The module graph is unchanged, so its stylesheet links are kept.
   * The caller must rebuild when the returned entry differs from the served one.
   */
  updatePage(changedPaths: readonly string[]): Promise<AppDevPrepareResult>;
  /** Copy the stylesheets of the application next to the page, which can link them by name. */
  publishStyles(): void;
  /**
   * Link the stylesheets the bundler wrote, and only those: they hold everything
   * the scripts import, including packages, in import order. A stylesheet linked
   * by the HTML itself is not part of this.
   *
   * `outputs` are the files of the last bundle and `sources` the stylesheets that
   * went into it. Both have to be complete, because links that are no longer
   * backed by an output are removed. A fresh build starts with the links of
   * the page. Later a requested chunk brings its own links to the tab that
   * requested it. Keep watching those styles without adding them to the page.
   */
  publishBundleCss(
    outputs: readonly string[],
    sources: readonly string[],
    change?: 'request' | 'edit',
    chunks?: { page: readonly string[]; requested: readonly string[] },
  ): AppDevBundleCss;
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
 * dev server 의 lifecycle controller — prepare / publishStyles / HMR-related dispatch.
 * runServe 가 watch debounce 후 controller 의 각 method 를 호출. state 는 closure 가 든다.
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
  // Which files each stylesheet was built from, as of its last successful run.
  let stylesheetGraph: StylesheetGraph = new Map();
  // A failed run reports no inputs, so nothing tells which edit would fix it.
  // Retry these on every edit until they succeed.
  const failedStylesheets = new Set<string>();
  // Those that only the full pipeline can process: from a run that failed, or missed until now.
  const failedPipelinePaths = new Set<string>();
  const outsideStyles = new OutsideStyles(root);
  // #71: sass @import reverse-dep 맵. prepare(full pipeline) 와 fast-path(rebuildScssIncremental) 가
  // 갱신하고, isSassOnlyChange 가 조회해 dep 있는 파일은 fast-path 박탈 → full pipeline 의 transitive
  // 재컴파일로 dependents 까지 갱신. 세션 내내 누적.
  const sassReverseDep = new Map<string, Set<string>>();
  // Stylesheets of the last bundle by href, with a digest of their contents.
  let bundleCss = new Map<string, string>();
  // Only these belong to the HTML, even after a route was opened in another tab.
  let pageCss = new Set<string>();
  // The stylesheets that went into them, by their names in the application.
  let bundledSources = new Set<string>();
  // Stays for the whole session once there is something to prepare.
  let prepared: PreparedStyles | null = null;
  // As the bundler was told last.
  let place: PreparedStylesPlace | undefined;
  // HTML env (ZNTC_*) cache + warning dedupe. dev 세션 내 envDir 변경은 restartTriggers
  // 가 process 를 재시작하므로 메모이즈 안전. warning 은 같은 key 로 매 rebuild 마다
  // 출력되면 노이즈 — Set 으로 1회 limit.
  let htmlEnvCache: { mode: string; dir: string; env: Record<string, string> } | null = null;
  const warnedHtmlEnv = new Set<string>();
  // The files of the application by their real paths, and everything else that is read.
  let sources: string[] = [];
  let inputs: string[] = [];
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

  // Tools and the bundler know the real path of the application only.
  const realRoot = realpathSync(root);
  const nameInApp = (path: string): string =>
    isInside(realRoot, path) ? join(root, relative(realRoot, path)) : path;
  const realNameOf = (path: string): string =>
    isInside(root, path) ? join(realRoot, relative(root, path)) : path;

  function publishPage(options: AppDevPrepareOptions): ReturnType<typeof prepareAppDevSync> {
    const linked: string[] = [];
    const inputs: string[] = [];
    const copied: string[] = [];
    const page = prepareAppDevSync({
      ...options,
      _linkedStylesheets: linked,
      _pageInputs: inputs,
      _publicFiles: copied,
    });
    linkedStylesheets = new Set(linked);
    pageInputs = new Set(inputs.map(nameInApp));
    if (options._copyPublic) publicFiles = new Set(copied);
    return page;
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

  /** Whether the HTML itself links the stylesheet. */
  const isLinked = (cssPath: string): boolean => linkedStylesheets.has(relative(root, cssPath));

  /**
   * Links that show an edit of `cssPath`. None when only the bundle contains it,
   * which reports its own stylesheet once it is rebuilt. Anything else is reached
   * in a way we do not know, and a link the page does not have reloads it.
   */
  const linksShowing = (cssPath: string): string[] =>
    !isLinked(cssPath) && bundledSources.has(nameInApp(realPathOr(cssPath)))
      ? []
      : [joinUrl(base, relative(root, cssPath).replaceAll(sep, '/'))];

  const contentsOf = (name: string): Buffer => prepared?.read(name) ?? readFileSync(name);

  // The versions of files that `isMissed` was true for. Some never get a result.
  const missedVersions = new Map<string, string | null>();

  /**
   * Whether the bundler has reached a stylesheet of the application before we knew of it. When a
   * folder is renamed, the system may name only the folder.
   */
  function isMissed(path: string): boolean {
    if (isExternal(path) || !(isCssFile(path) || isCssPreprocessorFile(path))) return false;
    if (path.split(sep).includes('node_modules') || prepared?.has(path) || !isFile(path))
      return false;
    const current = version(path);
    if (missedVersions.get(path) === current) return false;
    missedVersions.set(path, current);
    return true;
  }

  // Stylesheets and source maps we copied next to the page, relative to the root.
  const copiedStyles = new Set<string>();

  /** The stylesheet at `path` is gone. Its name may belong to something else by now. */
  function removeStyle(path: string): void {
    for (const name of [path, `${path}.map`]) {
      if (!copiedStyles.delete(name) || linkedStylesheets.has(name) || publicFiles.has(name))
        continue;
      rmSync(join(outdir, name), { force: true });
    }
  }

  /** Copy stylesheets next to the page. Those it links itself belong to the page builder. */
  function copyStyles(files: readonly { name: string; contents: Buffer }[]): void {
    if (sources.length === 0) {
      sources = realPathsOf(root, collectAppFiles(root, { skipDir: outdir }));
    }
    const outputs = files
      .map(({ name, contents }) => ({ path: relative(root, name), contents }))
      .filter(({ path }) => !linkedStylesheets.has(path));
    writeOutputArtifacts(outputs, {
      // Also a stylesheet that was created since.
      entryPoints: [...inputs, ...files.map(({ name }) => name)],
      _sources: sources,
      outdir,
      allowOverwrite: opts.allowOverwrite,
    });
    for (const { path } of outputs) copiedStyles.add(path);
  }

  /** Put new results in place: next to the page, and where the bundler reads them. */
  function applyStyles(made: readonly PreparedStylesheet[]): void {
    copyStyles(
      made.flatMap(({ name, files }) => {
        const map = files.get(`${name}.map`);
        const css = files.get(name);
        return [
          { name, contents: css === undefined ? readFileSync(name) : Buffer.from(css) },
          ...(map === undefined ? [] : [{ name: `${name}.map`, contents: Buffer.from(map) }]),
        ];
      }),
    );
    for (const { source, files } of made) if (files.size > 0) prepared?.replace(source, files);
    // A linked stylesheet contains the files it imports.
    const isOnPage = made.some(({ name }) => isLinked(name) || pageInputs.has(name));
    if (isOnPage && preparedOptions) {
      publishPage({ ...preparedOptions, clean: false, _stylesOnly: true });
    }
  }

  const loadPostcss = (): Promise<LoadedPostcss | null> =>
    loadAppPostcss(
      root,
      configEnv,
      opts.logLevel,
      fallbackRequire,
      opts.postcssOverride,
      opts.cssAutoDiscoverRoot,
    );

  const controller: AppDevController = {
    root,
    outdir,
    base,
    async prepare(editedPaths = null) {
      if (!editedPaths || editedPaths.some(isPublicFile)) publicStale = true;
      // An earlier failure left its files without a result.
      const dirtyPaths = editedPaths && [...new Set([...editedPaths, ...failedPipelinePaths])];
      for (const path of dirtyPaths ?? []) failedPipelinePaths.add(path);
      const isUpdate = prepared !== null && dirtyPaths !== null;
      const styles = await prepareAppStyles(root, outdir, configEnv, opts.logLevel, 'dev', deps, {
        previous: prepared,
        dirtyPaths,
        sassReverseDep,
        // RFC #3833 v3 D1a'' Phase 2: build path (runAppBuild) 와 동일하게 caller
        // (runAppDev) 의 explicit `css({postcss:{...override}})` 를 전달. dev/build divergence 해소.
        postcssOverride: opts.postcssOverride ?? null,
        // issue #3857 — controller 가 cssAutoDiscoverRoot 도 prepare 로 forward.
        cssAutoDiscoverRoot: opts.cssAutoDiscoverRoot ?? null,
        outsideStyles,
      });
      // The bundler may have named others in the meantime.
      for (const path of dirtyPaths ?? failedPipelinePaths) failedPipelinePaths.delete(path);
      if (styles) prepared = styles.prepared;
      if (!styles) stylesheetGraph = new Map();
      else if (styles.postcssGraph) {
        // Every stylesheet was processed again, including those that had failed.
        if (styles.isComplete) stylesheetGraph = styles.postcssGraph;
        else for (const [name, inputs] of styles.postcssGraph) stylesheetGraph.set(name, inputs);
        failedStylesheets.clear();
      }
      const envDir = resolve(opts.envDir ?? root);
      sources = styles?.sources ?? realPathsOf(root, collectAppFiles(root, { skipDir: outdir }));
      inputs = otherInputs(sources, [
        ...(opts._configInputs ?? []),
        ...(styles?.inputs ?? []),
        ...readBy(stylesheetGraph).map(realNameOf),
        join(root, opts.entryHtml ?? 'index.html'),
      ]);
      const cssFiles = styles?.generated ?? [];
      const cssRels = cssFiles.map((name) => relative(root, name));
      // Check later CSS and bundle destinations before replacing HTML. The
      // initial prepare does not yet have a graph, so include original inputs.
      const bundleNames = ['index.html', 'bundle.js', `${APP_DEV_BUNDLE_CSS}.css`];
      const outputNames = new Set([...bundleNames, ...cssRels]);
      for (const path of sources) if (isCssFile(path)) outputNames.add(relative(realRoot, path));
      validateOutputArtifacts(
        Array.from(outputNames, (path) => ({ path, contents: new Uint8Array() })),
        {
          entryPoints: inputs,
          _sources: sources,
          outdir,
          allowOverwrite: opts.allowOverwrite,
        },
      );
      const nextPlace = prepared?.describe(usesPostcss());
      const isMoved = JSON.stringify(nextPlace) !== JSON.stringify(place);
      place = nextPlace;
      const options: AppDevPrepareOptions = {
        root: styles ? realRoot : root,
        _configInputs: inputs,
        _sources: sources,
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
        _preparedStyles: place,
      };
      if (publicStale) removeDeletedPublicFiles();
      const page = publishPage({ ...options, _copyPublic: publicStale });
      publicStale = false;
      preparedOptions = options;
      firstPrepare = false;
      // The page itself links one. It was published as it is.
      if (outsideStyles.adopt(pageInputs, usesPostcss())) {
        const again = await controller.prepare([]);
        return { ...again, stylesAdopted: again.stylesAdopted || isMoved };
      }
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
      injectAppDevCssLinks(outdir, Array.from(pageCss));
      // The HTML can link generated CSS by name, so copy it next to the page. Only
      // needed when a Sass file or a CSS Module changed.
      if (
        cssFiles.length > 0 &&
        (!isUpdate || dirtyPaths?.some((p) => isCssPreprocessorFile(p) || isCssModuleFile(p)))
      ) {
        copyStyles(cssFiles.map((name) => ({ name, contents: contentsOf(name) })));
      }
      return {
        ...page,
        protectedInputs: inputs,
        sources,
        preparedStyles: place,
        stylesAdopted: outsideStyles.takeAdopted() || isMoved,
      };
    },
    async updateStyles(changedPaths) {
      const outside = outsideStyles.stale(changedPaths);
      if (failedPipelinePaths.size > 0 || outsideStyles.isIncomplete) {
        return { pipeline: [...failedPipelinePaths, ...outside], hrefs: [], recovered: false };
      }
      const edited = changedPaths.filter(isPlainStylesheet);
      const retried = Array.from(failedStylesheets);
      const direct = new Set([...edited, ...retried]);
      const pipeline: string[] = [];
      const sources: string[] = [];
      const stale = new Set([
        ...direct,
        ...findDependentStylesheets(stylesheetGraph, changedPaths),
      ]);
      // Compiling Sass can fail as well, so note all of them before starting.
      for (const path of stale) failedStylesheets.add(path);
      for (const path of stale) {
        const sass = sassSourceOf(path);
        const maker = sassNamesOf(path).find((name) => prepared?.names(name).includes(path));
        if (maker !== sass) {
          // A plain stylesheet came or went beside a Sass file, whose CSS gets another name.
          pipeline.push((maker ?? sass)!);
        } else if (sass ?? existsSync(path)) {
          sources.push(sass ?? path);
        } else {
          prepared?.drop(path);
          stylesheetGraph.delete(path);
          failedStylesheets.delete(path);
          removeStyle(relative(root, path));
        }
      }
      if (pipeline.length > 0) return { pipeline, hrefs: [], recovered: false };

      const { logLevel } = opts;
      // Most edits are scripts that no stylesheet reads.
      const isNeeded = prepared !== null && (sources.length > 0 || outside.length > 0);
      const postcss = isNeeded ? await loadPostcss() : null;
      const context = { root, postcss, logLevel, fallbackRequire };
      const outsideRecovered = outsideStyles.hasFailed(outside);
      if (outside.length > 0 && prepared) {
        // The bundler watches the results, and shows them once it has rebuilt.
        await outsideStyles.process(outside, { ...context, prepared, outdir });
      }
      const linkedOutside = outside.some((path) => pageInputs.has(path));
      if (linkedOutside && preparedOptions) {
        publishPage({ ...preparedOptions, clean: false, _stylesOnly: true });
      }
      const made = sources.length > 0 ? await prepareStylesheets(sources, context) : [];
      // Scripts are edited often, and seldom change a stylesheet that is made from them.
      const changed = made.filter(
        ({ name, files }) =>
          direct.has(name) ||
          Array.from(files).some(
            ([file, contents]) => !prepared?.read(file)?.equals(Buffer.from(contents)),
          ),
      );
      const updated = changed.map(({ name }) => name);
      failedStylesheets.clear();

      const recovered = retried.length > 0 || outsideRecovered;
      // A CSS Module also defines the class names its importers use.
      const modules = changed.filter(({ name }) => isCssModuleFile(name));
      if (modules.length > 0) {
        return { pipeline: modules.map(({ source }) => source), hrefs: [], recovered };
      }
      for (const { name, inputs } of made) {
        if (postcss) stylesheetGraph.set(name, toApplicationInputs(inputs, root, outdir));
      }
      if (changed.length > 0) applyStyles(changed);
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
      const page = await controller.prepare(changedPaths);
      controller.publishStyles();
      return page;
    },
    publishStyles() {
      const skipDirs = place ? generatedDirs(root, outdir) : [outdir];
      const names = new Set(collectAppFiles(root, { skipDirs, predicate: isCssFile }));
      for (const source of prepared?.sources() ?? []) {
        if (outsideStyles.has(source)) continue;
        for (const name of prepared?.names(source) ?? []) if (isCssFile(name)) names.add(name);
      }
      const paths = new Set(Array.from(names, (name) => relative(root, name)));
      for (const path of copiedStyles) if (isCssFile(path) && !paths.has(path)) removeStyle(path);
      copyStyles(Array.from(names, (name) => ({ name, contents: contentsOf(name) })));
    },
    publishBundleCss(outputs, sources, change, chunks) {
      const next = new Map<string, string>();
      for (const output of outputs) {
        // The bundler writes these to the top of the output directory.
        const name = basename(output);
        if (!name.startsWith(APP_DEV_BUNDLE_CSS) || !isCssFile(name)) continue;
        const contents = readFileSync(join(outdir, name));
        const { createHash } = process.getBuiltinModule('node:crypto');
        next.set(joinUrl(base, name), createHash('sha1').update(contents).digest('hex'));
      }
      const previous = bundleCss;
      bundleCss = next;
      bundledSources = new Set(sources.map(nameInApp));
      const hrefs = Array.from(next.keys());
      const hrefOf = (path: string) => joinUrl(base, basename(path));
      const entry = chunks && new Set(chunks.page.map(hrefOf));
      const requested = chunks && new Set(chunks.requested.map(hrefOf));
      const links = hrefs.filter((href) => {
        if (entry) return entry.has(href);
        // Older hosts only identify requests with no concurrent edits.
        if (!change) return true;
        return previous.has(href) ? pageCss.has(href) : change !== 'request';
      });
      const pageChanged = links.length !== pageCss.size || links.some((href) => !pageCss.has(href));
      if (pageChanged) {
        pageCss = new Set(links);
        injectAppDevCssLinks(outdir, links);
        pruneAppDevCssLinks(outdir, pageCss);
      }
      const changed = hrefs.filter(
        (href) => previous.has(href) && previous.get(href) !== next.get(href),
      );
      const lazy = changed.filter((href) => !pageCss.has(href));
      return {
        linksChanged:
          pageChanged ||
          Array.from(previous.keys()).some((href) => !next.has(href)) ||
          hrefs.some((href) => !previous.has(href) && !requested?.has(href)),
        hrefs: changed,
        ...(lazy.length ? { lazyHrefs: new Set(lazy) } : {}),
      };
    },
    adoptStyles(used, unloadable, complete) {
      const released = complete && outsideStyles.release(used, prepared);
      // A plugin may have loaded Sass or a CSS Module, which is then none of our business.
      const plain = used.filter((path) => isCssFile(path) && !isCssModuleFile(path));
      const missed = [...(usesPostcss() ? plain : []), ...unloadable]
        .map(nameInApp)
        .filter(isMissed);
      for (const path of missed) failedPipelinePaths.add(path);
      const adopted = outsideStyles.adopt([...plain, ...unloadable], usesPostcss());
      return adopted || released || missed.length > 0;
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
      if (sassReverseDep.has(absPath)) return true;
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
          ...sassReverseDep.keys(),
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
      return isCssFile(absPath) || isCssPreprocessorFile(absPath);
    },
    isSassOnlyChange(absPath) {
      // Sass fast-path 자격 — non-module `.scss/.sass` 단일 변경.
      if (!isCssPreprocessorFile(absPath) || isCssModulePreprocessorFile(absPath)) return false;
      // #71: 다른 root scss 가 @import 하는 파일(reverse-dep 보유)은 fast-path 박탈 — 단일 파일만
      // 재컴파일하면 그것을 쓰는 root scss 가 stale 로 남는다. full pipeline 의 transitive 재컴파일로
      // dependents 까지 갱신하도록 false 반환.
      return !isExternal(absPath) && !sassReverseDep.has(absPath);
    },
    async rebuildScssIncremental(absPath) {
      // A new or deleted file, or one whose CSS gets another name.
      if (!existsSync(absPath) || !prepared?.names(absPath).includes(compiledCssPath(absPath))) {
        return null;
      }
      // PostCSS 가 켜져 있으면 fast-path 가 부정확한 결과 (Tailwind/autoprefixer 등이
      // skip 됨) — full reload 로 fallback.
      if (usesPostcss()) return null;
      // 직전 full pipeline 이 실패했으면 그 파일들까지 함께 다시 처리해야 한다.
      if (failedPipelinePaths.size > 0) return null;
      const context = { root, postcss: null, logLevel: 'silent', fallbackRequire };
      const made = await prepareStylesheets([absPath], context);
      for (const { source, sassInputs } of made) {
        // #71: 이 파일이 새로 @import 하게 된 partial 을 reverse-dep 에 반영 — 다음 그 partial 변경
        // 시 fast-path 박탈되어 이 root 가 재컴파일된다.
        recordSassReverseDep(sassReverseDep, source, sassInputs.map(nameInApp));
      }
      applyStyles(made);
      return made.flatMap(({ name }) => linksShowing(name));
    },
  };
  return controller;
}
