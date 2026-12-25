/**
 * withZntc — lets the Expo CLI bundle iOS and Android with ZNTC:
 *
 *   // metro.config.js
 *   const { getDefaultConfig } = require('expo/metro-config');
 *   const { withZntc } = require('@zntc/react-native');
 *   module.exports = withZntc(getDefaultConfig(__dirname));
 *
 * Only public Metro options are used. The Expo CLI still starts Metro, which keeps
 * the manifest, the web app, API routes and everything else that is not a native bundle.
 *
 *   - resolver.resolveRequest      ends Metro's own graph of a native export at its entry
 *   - serializer.customSerializer  puts the bundle and assets of ZNTC in its place
 *   - server.enhanceMiddleware     answers the bundle requests of apps in development
 */

import { existsSync, readdirSync, readFileSync, statSync, watch } from 'node:fs';
import type { IncomingMessage, Server, ServerResponse } from 'node:http';
import { createRequire } from 'node:module';
import type { Socket } from 'node:net';
import { dirname, isAbsolute, join, relative, resolve, sep } from 'node:path';

import { formatErrors, type ZntcPlugin } from '@zntc/core';
import * as jscSafeUrl from 'jsc-safe-url';

import { createHmrBridge } from './dev-server/hmr-bridge.ts';
import { logBundle, logError } from './dev-server/logger.ts';
import { buildRnDevServerOptions, type CustomizeFrame } from './dev-server/options.ts';
import {
  createPlatformStateRegistry,
  type PlatformStateRegistry,
} from './dev-server/platform-state.ts';
import {
  handleBundleRequest,
  handleHmrMapRequest,
  handleMapRequest,
  isBundleRoute,
  isHmrMapRoute,
  isMapRoute,
} from './dev-server/routes/bundle.ts';
import { handleSymbolicateRequest, isSymbolicateRoute } from './dev-server/routes/symbolicate.ts';
import { postProcessSourceMap } from './dev-server/sourcemap.ts';
import type { Middleware } from './dev-server/types.ts';
import type { CustomResolver } from './metro-resolver-types.ts';
import { escapeRegex } from './plugins/escape-regex.ts';
import { normalizeExt } from './plugins/internal.ts';
import { bundleRn, type RnBundleInput } from './preset.ts';
import { resolveRnPolyfills, tryResolve } from './rn-constants.ts';
import { WINTER_POLYFILL_WARNING_PATTERN } from './withExpo.ts';

type NativePlatform = 'ios' | 'android';
type Options = Record<string, unknown>;

/** The parts of a Metro config that are read here. */
export interface ExpoMetroConfig {
  projectRoot?: string;
  resolver?: {
    sourceExts?: readonly string[];
    assetExts?: readonly string[];
    blockList?: RegExp | RegExp[];
    nodeModulesPaths?: readonly string[];
    extraNodeModules?: Record<string, string>;
    resolveRequest?: unknown;
  };
  transformer?: {
    babelTransformerPath?: string;
    assetRegistryPath?: string;
    assetPlugins?: readonly string[];
    publicPath?: string;
  };
  serializer?: {
    customSerializer?: unknown;
    getPolyfills?: (options: { platform: string }) => readonly string[];
    getModulesRunBeforeMainModule?: (entry: string) => readonly string[];
  };
  server?: {
    enhanceMiddleware?: unknown;
    rewriteRequestUrl?: (url: string) => string;
    unstable_serverRoot?: string | null;
    port?: number;
  };
  symbolicator?: { customizeFrame?: unknown };
}

export interface WithZntcOptions {
  /** Native platforms that ZNTC bundles. Metro keeps the others. Default: both. */
  platforms?: readonly NativePlatform[];
  /** Options of the ZNTC build, applied over the React Native preset. */
  override?: RnBundleInput['override'];
}

interface MetroServer {
  /** The config after the Expo CLI has completed it. */
  _config?: ExpoMetroConfig;
}

type MetroResolver = (
  context: {
    originModulePath: string;
    customResolverOptions?: Options;
    resolveRequest: MetroResolver;
  },
  moduleName: string,
  platform: string | null,
) => unknown;

interface MetroGraph {
  dependencies: Map<string, unknown>;
  transformOptions: {
    platform?: string | null;
    dev: boolean;
    minify: boolean;
    customTransformOptions?: Options;
  };
}

interface SerializerOptions {
  runModule?: boolean;
  serializerOptions?: Options;
  serverRoot?: string;
  sourceMapUrl?: string;
}

interface Artifact {
  type: string;
  filename: string;
  source: string | Buffer;
}

type Serializer = (
  entry: string,
  preModules: readonly unknown[],
  graph: MetroGraph,
  options: SerializerOptions,
) => Promise<{ artifacts: Artifact[]; assets: unknown[] }>;

/** What Metro registers for an asset, and the files that belong to it. */
interface AssetData {
  files: readonly string[];
  fileSystemLocation: string;
  [key: string]: unknown;
}

interface BundleRequest {
  /** Folders of the packages that exist once, by name. */
  alias: Record<string, string>;
  entry: string;
  platform: NativePlatform;
  dev: boolean;
  minify: boolean;
  sourcemap: boolean;
  /** Folder of the Expo Router routes, relative to the project. */
  routerRoot: unknown;
  reactCompiler: unknown;
}

const isServer = (options: Options | undefined): boolean =>
  options?.environment === 'node' || options?.environment === 'react-server';

/** Expo's own modules, found the way `expo` finds them. The app may not see them itself. */
function requireExpo(projectRoot: string, id: string): any {
  const fromProject = createRequire(join(projectRoot, 'package.json'));
  return createRequire(fromProject.resolve('expo/package.json'))(id);
}

/**
 * Loads assets as Metro does with the plugins of the app, so that the names, scales and
 * hashes in the bundle are the ones expo-asset and expo-updates look for.
 */
function createExpoPlugin(
  config: ExpoMetroConfig,
  projectRoot: string,
  platform: NativePlatform,
  assets: AssetData[],
): ZntcPlugin {
  const { assetPlugins = [], assetRegistryPath, publicPath = '/assets' } = config.transformer ?? {};
  const exts = (config.resolver?.assetExts ?? []).map((ext) => escapeRegex(normalizeExt(ext)));
  return {
    name: 'zntc:expo',
    setup(build) {
      const fromReactNative = createRequire(
        createRequire(join(projectRoot, 'package.json')).resolve('react-native/package.json'),
      );
      const registry = fromReactNative.resolve(
        assetRegistryPath ?? '@react-native/assets-registry/registry',
      );
      const { getUniversalAssetData } = requireExpo(
        projectRoot,
        '@expo/metro-config/build/transform-worker/getAssets',
      );
      build.onLoad({ filter: new RegExp(`(?:${exts.join('|')})$`) }, async ({ path }) => {
        const data: AssetData = await getUniversalAssetData(
          path,
          relative(projectRoot, path),
          assetPlugins,
          platform,
          publicPath,
        );
        assets.push(data);
        const { files: _files, fileSystemLocation: _location, path: _path, ...registered } = data;
        return {
          contents: `module.exports = require(${JSON.stringify(registry)}).registerAsset(${JSON.stringify(registered)});`,
          loader: 'js',
        };
      });
      // Expo turns these into a web view with a web bundle of its own.
      build.onLoad({ filter: /^(?!.*[\\/]node_modules[\\/]).*\.[jt]sx$/ }, ({ path }) => {
        if (/^(?:\s|\/\/.*|\/\*[^]*?\*\/)*['"]use dom['"]/.test(readFileSync(path, 'utf8'))) {
          throw new Error("ZNTC does not support DOM components ('use dom') yet");
        }
        return null;
      });
      // Styles only apply to the web.
      build.onLoad({ filter: /\.(?:css|scss|sass)$/ }, ({ path }) => ({
        contents: `module.exports = ${/\.module\.\w+$/.test(path) ? '{ unstable_styles: {} }' : '{}'};`,
        loader: 'js',
      }));
    },
  };
}

/** In a workspace Expo uses one copy of native modules and of packages with a React context. */
async function pinnedPackages(
  config: ExpoMetroConfig,
  projectRoot: string,
  platform: NativePlatform,
): Promise<Record<string, string>> {
  const { exp } = requireExpo(projectRoot, '@expo/config').getConfig(projectRoot, {
    skipSDKVersionRequirement: true,
  });
  const isWorkspace = (config.server?.unstable_serverRoot ?? projectRoot) !== projectRoot;
  if (!(exp.experiments?.autolinkingModuleResolution ?? isWorkspace)) return {};
  const cli = requireExpo(
    projectRoot,
    '@expo/cli/build/src/start/server/metro/createExpoAutolinkingResolver',
  );
  const input = await cli.createAutolinkingModuleResolverInput({
    platforms: [platform],
    projectRoot,
  });
  return input[platform]?.resolvedModulePaths ?? {};
}

let warnedAboutReactCompiler = false;

function bundleInput(
  config: ExpoMetroConfig,
  projectRoot: string,
  request: BundleRequest,
  override: WithZntcOptions['override'],
  assets: AssetData[] = [],
): RnBundleInput {
  const { resolver = {}, serializer = {}, transformer = {} } = config;
  const { platform, routerRoot, reactCompiler: _, alias, ...rest } = request;
  // Whoever looks up an asset has to ask the registry that it was entered in.
  const reactNative = dirname(tryResolve('react-native/package.json', projectRoot) ?? projectRoot);
  const assetRegistry = tryResolve('@react-native/assets-registry/package.json', reactNative);
  const registryAlias = assetRegistry && {
    '@react-native/assets-registry': dirname(assetRegistry),
  };
  const appRoot = JSON.stringify(resolve(projectRoot, String(routerRoot ?? 'app')));
  const define: Record<string, string> = {
    'process.env.EXPO_ROUTER_APP_ROOT': appRoot,
    'process.env.EXPO_ROUTER_ABS_APP_ROOT': appRoot,
    'process.env.EXPO_PROJECT_ROOT': JSON.stringify(projectRoot),
  };
  // The Expo CLI has already read the .env files.
  for (const [name, value] of Object.entries(process.env)) {
    if (/^EXPO_PUBLIC_\w+$/.test(name)) define[`process.env.${name}`] = JSON.stringify(value);
  }
  if (request.reactCompiler && !warnedAboutReactCompiler) {
    warnedAboutReactCompiler = true;
    console.warn('[zntc] React Compiler is not applied. The app works the same without it.');
  }
  // The entry can lie outside of the project, for example `expo-router/entry`.
  const tsconfigPath = ['tsconfig.json', 'jsconfig.json']
    .map((name) => join(projectRoot, name))
    .find((path) => existsSync(path));
  // The preset adds these itself.
  const own = new Set(resolveRnPolyfills(projectRoot));
  const babelTransformer = transformer.babelTransformerPath;
  return {
    ...rest,
    projectRoot,
    rnPlatform: platform,
    extra: {
      // Not `watchFolders`: they list all of a workspace, and ZNTC follows its modules itself.
      nodeModulesPaths: [...(resolver.nodeModulesPaths ?? [])],
      sourceExts: resolver.sourceExts?.filter((ext) => !/^\.?(?:css|scss|sass)$/.test(ext)),
      assetExts: resolver.assetExts && [...resolver.assetExts],
      blockList: resolver.blockList && [resolver.blockList].flat(),
      fallback: resolver.extraNodeModules,
      metroResolveRequest: resolver.resolveRequest as CustomResolver | undefined,
      babelTransformerPath: /[\\/]metro-config[\\/]/.test(babelTransformer ?? '')
        ? undefined
        : babelTransformer,
      polyfills: serializer.getPolyfills?.({ platform }).filter((path) => !own.has(path)),
      prelude: serializer
        .getModulesRunBeforeMainModule?.(request.entry)
        .filter((path) => !/[\\/]InitializeCore(?:\.js)?$/.test(path)),
      additionalPlugins: [createExpoPlugin(config, projectRoot, platform, assets)],
      // The plugin above gives the same result for the same file.
      preserveSafePlugins: !resolver.resolveRequest,
      silentConsoleErrorPatterns: [WINTER_POLYFILL_WARNING_PATTERN],
    },
    // Metro knows a package by its real path, whatever link leads to it.
    override: {
      preserveSymlinks: false,
      tsconfigPath,
      ...override,
      alias: { ...alias, ...registryAlias, ...override?.alias },
      define: { ...define, ...override?.define },
    },
  };
}

/** Bundles for `expo export` and `expo export:embed`. */
async function exportBundle(
  config: ExpoMetroConfig,
  projectRoot: string,
  serialize: Serializer,
  override: WithZntcOptions['override'],
  ...[entry, , graph, options]: Parameters<Serializer>
): ReturnType<Serializer> {
  const { dev, minify, platform, customTransformOptions = {} } = graph.transformOptions;
  const assets: AssetData[] = [];
  const start = Date.now();
  const native = platform as NativePlatform;
  const request: BundleRequest = {
    alias: await pinnedPackages(config, projectRoot, native),
    entry,
    platform: native,
    dev,
    minify,
    sourcemap: Boolean(options.sourceMapUrl),
    routerRoot: customTransformOptions.routerRoot,
    reactCompiler: customTransformOptions.reactCompiler,
  };
  const result = await bundleRn(
    bundleInput(
      config,
      projectRoot,
      request,
      // The serializer below adds the comment that names the map.
      { ...override, write: false, sourcemapMode: 'external' },
      assets,
    ),
  );
  const code = result.outputFiles.find((file) => !file.path.endsWith('.map'))?.text;
  if (result.errors.length > 0 || code === undefined) {
    throw new Error(formatErrors(result.errors) || 'ZNTC produced no bundle');
  }

  // Expo's serializer knows what the installed CLI expects, so it gets the bundle as
  // a script, which it does not wrap, in the place of the entry.
  const data = { code, lineCount: code.split('\n').length, map: [] };
  const script = {
    ...(graph.dependencies.get(entry) as object),
    dependencies: new Map(),
    output: [{ type: 'js/script', data }],
  };
  const { artifacts, ...others } = await serialize(
    entry,
    [],
    { ...graph, dependencies: new Map([[entry, script]]) },
    { ...options, runModule: false },
  );

  const rawMap = result.outputFiles.find((file) => file.path.endsWith('.map'))?.text;
  const js = artifacts.find((artifact) => artifact.type === 'js')!;
  const map = artifacts.find((artifact) => artifact.type === 'map');
  if (map && rawMap) {
    const content = JSON.parse(postProcessSourceMap(rawMap));
    const root = options.serverRoot ?? projectRoot;
    content.sources = content.sources.map((source: string) => {
      const path = resolve(projectRoot, source);
      return isAbsolute(source) || existsSync(path)
        ? `/${relative(root, path).split(sep).join('/')}`
        : source;
    });
    content.debugId = JSON.parse(String(map.source)).debugId;
    map.source = JSON.stringify(content);
    // Up to SDK 57 the serializer also runs hermesc, there with the map of the script above.
    if (js.filename.endsWith('.hbc')) {
      const { buildHermesBundleAsync } = requireExpo(
        projectRoot,
        '@expo/metro-config/build/serializer/exportHermes',
      );
      const compiled = await buildHermesBundleAsync({
        projectRoot,
        filename: entry,
        code,
        map: map.source,
        minify: true,
      });
      js.source = compiled.hbc;
      map.source = compiled.sourcemap;
    }
  }

  logBundle('done', request.platform, relative(projectRoot, entry), `(${Date.now() - start}ms)`);
  // Also those of modules dropped as unused: Metro lists them for expo-updates, which
  // expects every file of that list in the app.
  return { ...others, artifacts, assets };
}

/** Requests of an app in development. Returns false for what Metro has to answer. */
function createDevHandler(
  config: ExpoMetroConfig,
  projectRoot: string,
  isNative: (platform: unknown) => platform is NativePlatform,
  override: WithZntcOptions['override'],
): (req: IncomingMessage, res: ServerResponse) => Promise<boolean> {
  const serverRoot = config.server?.unstable_serverRoot ?? projectRoot;
  const port = config.server?.port ?? 8081;
  const sourceExts = config.resolver?.sourceExts ?? ['js', 'ts', 'tsx'];
  const hmr = createHmrBridge({ path: '/hot' });
  const registries = new Map<string, PlatformStateRegistry>();
  const upgraded = new WeakSet<Server>();
  const watchedRoots = new Set<string>();

  // Routes are found by listing a folder, which the watcher of the modules does not do.
  const watchRoutes = (root: string): void => {
    if (watchedRoots.has(root) || !existsSync(root)) return;
    watchedRoots.add(root);
    const list = (): string => readdirSync(root, { recursive: true }).sort().join('\n');
    let known = list();
    let timer: NodeJS.Timeout | undefined;
    watch(root, { recursive: true }, (event) => {
      if (event !== 'rename') return;
      clearTimeout(timer);
      // Editors save by renaming, so look again when they are done.
      timer = setTimeout(() => {
        const current = existsSync(root) ? list() : '';
        if (current === known) return;
        known = current;
        for (const registry of registries.values()) void registry.stopAll();
        registries.clear();
        hmr.adapter.sendReload();
      }, 100);
    });
  };

  const aliases = new Map<NativePlatform, Promise<Record<string, string>>>();
  const platformsFor = async (
    url: URL,
    platform: NativePlatform,
  ): Promise<PlatformStateRegistry | null> => {
    if (!aliases.has(platform)) {
      aliases.set(platform, pinnedPackages(config, projectRoot, platform));
    }
    const alias = await aliases.get(platform)!;
    const base = join(
      serverRoot,
      decodeURIComponent(url.pathname).replace(/\.(?:bundle(?:\.js)?|map)$/, ''),
    );
    const entry = sourceExts
      .flatMap((ext) => [`.${platform}.${ext}`, `.native.${ext}`, `.${ext}`])
      .map((ext) => base + ext)
      .find((path) => existsSync(path));
    if (!entry) return null;
    const dev = url.searchParams.get('dev') !== 'false';
    const minify = url.searchParams.get('minify') === 'true';
    const key = [entry, platform, dev, minify].join('\0');
    let registry = registries.get(key);
    if (!registry) {
      const request: BundleRequest = {
        alias,
        entry,
        platform,
        dev,
        minify,
        sourcemap: true,
        routerRoot: url.searchParams.get('transform.routerRoot'),
        reactCompiler: url.searchParams.get('transform.reactCompiler'),
      };
      registry = createPlatformStateRegistry(
        buildRnDevServerOptions({ bundle: bundleInput(config, projectRoot, request, override) }),
        {
          onReady(state, event) {
            const status = state.buildError ? 'failed' : 'done';
            const detail = state.buildError ?? `(${state.fileCount} files)`;
            logBundle(status, platform, relative(projectRoot, entry), detail);
            if (!state.buildError && event.errors?.length) logError(formatErrors(event.errors));
          },
          onRebuild: hmr.callbacks.onRebuild,
        },
      );
      registries.set(key, registry);
      watchRoutes(resolve(projectRoot, String(request.routerRoot ?? 'app')));
    }
    return registry;
  };

  // The CLI closes sockets it does not know, so its listeners only see the other ones.
  const takeUpgrades = (server: Server | undefined): void => {
    if (!server || upgraded.has(server)) return;
    upgraded.add(server);
    const others = server.listeners('upgrade');
    server.removeAllListeners('upgrade');
    server.on('upgrade', (req, socket, head) => {
      if (req.url?.startsWith('/hot?bundler=zntc')) hmr.acceptUpgrade(req, socket as Socket);
      else for (const listener of others) listener.call(server, req, socket, head);
    });
  };

  return async (req, res) => {
    const normal = jscSafeUrl.toNormalUrl(req.url ?? '/');
    const target = config.server?.rewriteRequestUrl?.(normal) ?? normal;
    const url = new URL(target, `http://${req.headers.host ?? `localhost:${port}`}`);

    if (isSymbolicateRoute(url.pathname, req.method)) {
      let body = '';
      req.setEncoding('utf8');
      for await (const chunk of req) body += chunk;
      // Metro reads the body from here when a middleware has consumed the request.
      Object.assign(req, { rawBody: body });
      for (const { file } of JSON.parse(body).stack ?? []) {
        if (!URL.canParse(file ?? '')) continue;
        const bundle = new URL(jscSafeUrl.toNormalUrl(file));
        const platform = bundle.searchParams.get('platform');
        if (!isNative(platform) || !isBundleRoute(bundle.pathname)) continue;
        const registry = await platformsFor(bundle, platform);
        if (!registry) break;
        const customize = config.symbolicator?.customizeFrame as CustomizeFrame | undefined;
        await handleSymbolicateRequest(
          req,
          res,
          bundle,
          registry,
          platform,
          projectRoot,
          customize,
        );
        return true;
      }
      return false;
    }

    const platform = url.searchParams.get('platform');
    const isHmrMap = isHmrMapRoute(url.pathname);
    const isBundle = isBundleRoute(url.pathname);
    if (!isNative(platform) || !(isHmrMap || isBundle || isMapRoute(url.pathname))) return false;
    if (isServer({ environment: url.searchParams.get('transform.environment') })) return false;
    if (isHmrMap) {
      const registry = [...registries.values()].find((entry) => entry.platforms.has(platform));
      if (!registry) return false;
      handleHmrMapRequest(req, res, url, registry, platform);
      return true;
    }
    const registry = await platformsFor(url, platform);
    if (!registry) return false;
    takeUpgrades((req.socket as Socket & { server?: Server }).server);
    if (isBundle) {
      await handleBundleRequest(req, res, url, registry, platform, projectRoot, port);
    } else {
      handleMapRequest(req, res, url, registry, platform);
    }
    return true;
  };
}

export function withZntc<T extends ExpoMetroConfig>(config: T, options: WithZntcOptions = {}): T {
  // The CLI sets this for React Server Components and server functions.
  if (process.env.EXPO_USE_METRO_REQUIRE) {
    console.warn('[zntc] React Server Components need Metro, so withZntc() does nothing.');
    return config;
  }
  const projectRoot = config.projectRoot ?? process.cwd();
  const platforms: readonly unknown[] = options.platforms ?? ['ios', 'android'];
  const isNative = (platform: unknown): platform is NativePlatform => platforms.includes(platform);
  const serialize = config.serializer?.customSerializer as Serializer;
  const resolveRequest = config.resolver?.resolveRequest as MetroResolver | undefined;
  const enhance = config.server?.enhanceMiddleware as
    | ((middleware: Middleware, server: MetroServer) => Middleware)
    | undefined;
  // Unset in the process with which expo-updates lists assets. Metro has to do all of that.
  let server: MetroServer | undefined;

  const resolver: MetroResolver = (context, moduleName, platform) => {
    const custom = context.customResolverOptions;
    if (
      server &&
      custom?.exporting &&
      isNative(platform) &&
      !isServer(custom) &&
      // Entries are looked up from a folder.
      statSync(context.originModulePath, { throwIfNoEntry: false })?.isFile()
    ) {
      return { type: 'empty' };
    }
    return (resolveRequest ?? context.resolveRequest)(context, moduleName, platform);
  };

  const customSerializer: Serializer = (entry, preModules, graph, serializerOptions) => {
    const { platform, customTransformOptions } = graph.transformOptions;
    const isExport = serializerOptions.serializerOptions?.output === 'static';
    if (!server || !isExport || !isNative(platform) || isServer(customTransformOptions)) {
      return serialize(entry, preModules, graph, serializerOptions);
    }
    return exportBundle(
      { ...config, transformer: server._config?.transformer ?? config.transformer },
      projectRoot,
      serialize,
      options.override,
      entry,
      preModules,
      graph,
      serializerOptions,
    );
  };

  const enhanceMiddleware = (metro: Middleware, metroServer: MetroServer): Middleware => {
    server = metroServer;
    const next = enhance?.(metro, metroServer) ?? metro;
    const { transformer, server: serverConfig } = metroServer._config ?? config;
    const handle = createDevHandler(
      { ...config, transformer, server: serverConfig },
      projectRoot,
      isNative,
      options.override,
    );
    return (req, res, done) => {
      handle(req, res).then((handled) => {
        if (!handled) next(req, res, done);
      }, done);
    };
  };

  return {
    ...config,
    resolver: { ...config.resolver, resolveRequest: resolver },
    serializer: { ...config.serializer, customSerializer },
    server: { ...config.server, enhanceMiddleware },
  };
}
