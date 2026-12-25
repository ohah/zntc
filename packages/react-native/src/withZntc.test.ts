import { afterAll, afterEach, beforeAll, describe, expect, spyOn, test } from 'bun:test';
import { EventEmitter } from 'node:events';
import type { IncomingMessage, ServerResponse } from 'node:http';
import { mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { Readable } from 'node:stream';
import { runInNewContext } from 'node:vm';

import type { Middleware } from './dev-server/types.ts';
import { withZntc } from './withZntc.ts';

// The packages of an Expo app, reduced to what the adapter asks of them.
const files: Record<string, string> = {
  'package.json': '{"name":"app"}',
  'tsconfig.json': '{"compilerOptions":{"paths":{"@/*":["./src/*"]}}}',
  'index.js': `
    import './node_modules/expo-router/entry';
    import { color } from '@/theme';
    Object.assign(globalThis.result, {
      theme: color,
      logo: globalThis.getAsset(require('@/logo.png')),
      key: process.env.EXPO_PUBLIC_KEY,
    });`,
  'app/index.tsx': "import { color } from '@/theme'; export default 'home route in ' + color;",
  'src/logo.png': 'logo',
  'src/theme.ts': "import '@/global.css';\nexport const color: string = 'red';",
  'src/global.css': 'body { color: red; }',
  // Linked from the app, as in an isolated installation.
  '../store/expo-router/package.json': '{"name":"expo-router"}',
  '../store/node_modules/context/index.js': "module.exports = 'second copy';",
  'node_modules/context/package.json': '{"name":"context"}',
  'node_modules/context/index.js': "module.exports = 'copy of the app';",
  '../store/expo-router/entry.js': `
    const routes = require.context(process.env.EXPO_ROUTER_APP_ROOT, true, /\\.tsx$/);
    globalThis.getAsset = require('@react-native/assets-registry/registry').getAssetByID;
    globalThis.result = {
      routes: routes.keys().map((key) => routes(key).default),
      started: globalThis.started,
      context: require('context'),
    };`,
  'node_modules/react-native/package.json': '{"name":"react-native"}',
  'node_modules/react-native/index.js': '',
  'node_modules/react-native/rn-get-polyfills.js': 'module.exports = () => [];',
  'node_modules/react-native/Libraries/Core/InitializeCore.js': "globalThis.started = ['core'];",
  'node_modules/react-native/node_modules/@react-native/assets-registry/package.json': '{}',
  'node_modules/react-native/node_modules/@react-native/assets-registry/registry.js':
    'const all = []; module.exports = { registerAsset: (a) => all.push(a), getAssetByID: (i) => all[i - 1] };',
  // Another copy, as a package manager leaves it behind.
  'node_modules/@react-native/assets-registry/package.json': '{}',
  'node_modules/@react-native/assets-registry/registry.js':
    'module.exports = { getAssetByID: () => "wrong registry" };',
  'node_modules/expo/package.json': '{"name":"expo"}',
  'node_modules/expo/winter.js': "globalThis.started.push('winter');",
  'node_modules/@expo/config/package.json': '{"main":"index.js"}',
  'node_modules/@expo/config/index.js':
    'exports.getConfig = () => ({ exp: { experiments: { autolinkingModuleResolution: true } } });',
  'node_modules/@expo/cli/package.json': '{}',
  'node_modules/@expo/cli/build/src/start/server/metro/createExpoAutolinkingResolver.js': `
    exports.createAutolinkingModuleResolverInput = async ({ platforms, projectRoot }) => ({
      [platforms[0]]: { resolvedModulePaths: { context: projectRoot + '/node_modules/context' } },
    });`,
  'node_modules/@expo/metro-config/package.json': '{}',
  'node_modules/@expo/metro-config/build/transform-worker/getAssets.js': `
    const path = require('node:path');
    exports.getUniversalAssetData = async (file, local, plugins, platform, publicPath) => ({
      httpServerLocation: publicPath + '/' + path.dirname(local), name: path.parse(file).name,
      type: 'png', scales: [1], hash: 'h', fileHashes: ['h1'], platform,
      files: [file], fileSystemLocation: path.dirname(file),
    });`,
};

let root = '';
const write = (name: string, content: string): void => {
  mkdirSync(dirname(join(root, name)), { recursive: true });
  writeFileSync(join(root, name), content);
};

beforeAll(() => {
  root = join(realpathSync(mkdtempSync(join(tmpdir(), 'zntc-expo-'))), 'app');
  for (const [name, content] of Object.entries(files)) write(name, content);
  symlinkSync(join(root, '../store/expo-router'), join(root, 'node_modules/expo-router'), 'dir');
});
afterAll(() => rmSync(dirname(root), { recursive: true, force: true }));
afterEach(() => {
  delete process.env.EXPO_PUBLIC_KEY;
  delete process.env.EXPO_USE_METRO_REQUIRE;
});

const metroAnswer = { artifacts: ['metro'], assets: [] };
/** What Expo's serializer was given last. */
let serialized: unknown[] = [];

/** `getDefaultConfig(__dirname)` */
const expoConfig = () => ({
  projectRoot: root,
  resolver: { sourceExts: ['ts', 'tsx', 'js', 'json', 'css'], assetExts: ['png'] },
  transformer: { publicPath: '/assets', assetPlugins: [] },
  serializer: {
    getPolyfills: () => [],
    getModulesRunBeforeMainModule: () => [
      join(root, 'node_modules/react-native/Libraries/Core/InitializeCore.js'),
      join(root, 'node_modules/expo/winter.js'),
    ],
    customSerializer: async (...args: any[]) => {
      serialized = args;
      const script = args[2].dependencies.get(args[0])?.output[0];
      if (script?.type !== 'js/script') return metroAnswer;
      return {
        artifacts: [
          { type: 'js', filename: 'index.js', source: script.data.code },
          { type: 'map', filename: 'index.js.map', source: '{"debugId":"id"}' },
        ],
        assets: [],
      };
    },
  },
  server: { rewriteRequestUrl: (url: string) => url.replace('/virtual.', '/index.') },
});

const run = (code: string): any => {
  const context: Record<string, unknown> = { console, setTimeout: () => 0 };
  runInNewContext(`globalThis.global = globalThis;${code}`, context);
  return JSON.parse(JSON.stringify(context.result));
};

const expected = {
  routes: ['home route in red'],
  context: 'copy of the app',
  theme: 'red',
  logo: { httpServerLocation: '/assets/src', name: 'logo', fileHashes: ['h1'] },
  started: ['core', 'winter'],
};

describe('expo export', () => {
  const graph = (platform: string, entry: string) => ({
    dependencies: new Map([[entry, { output: [{ type: 'js/module' }] }]]),
    transformOptions: {
      platform,
      dev: false,
      minify: false,
      customTransformOptions: { routerRoot: 'app' },
    },
  });
  const options = { serializerOptions: { output: 'static' }, sourceMapUrl: 'index.js.map' };
  const exportWith = (config: any, platform: string, entry = join(root, 'index.js')) =>
    config.serializer.customSerializer(entry, [], graph(platform, entry), options);

  test('a native bundle has the routes, assets and settings of the app', async () => {
    process.env.EXPO_PUBLIC_KEY = 'from .env';
    const config: any = withZntc(expoConfig());
    config.server.enhanceMiddleware(() => {}, { _config: config });
    const { artifacts, assets } = await exportWith(config, 'ios');

    const result = run(artifacts[0].source);
    expect(result).toMatchObject({ ...expected, key: 'from .env' });
    // Names of files on this machine stay out of the bundle.
    expect(result.logo).not.toHaveProperty('files');
    expect(assets).toMatchObject([
      { name: 'logo', platform: 'ios', files: [join(root, 'src/logo.png')] },
    ]);

    const map = JSON.parse(artifacts[1].source);
    expect(map.debugId).toBe('id');
    expect(map.sources).toContain('/app/index.tsx');
    expect(serialized[3]).toMatchObject({ ...options, runModule: false });
  });

  test('an entry outside of the project uses the settings of the project', async () => {
    const config: any = withZntc(expoConfig());
    config.server.enhanceMiddleware(() => {}, { _config: config });
    const entry = join(root, '../store/expo-router/entry.js');
    const { artifacts } = await exportWith(config, 'ios', entry);
    const { routes, context } = run(artifacts[0].source);
    expect([routes, context]).toEqual([expected.routes, expected.context]);
  });

  test('Metro stops after the entry of a native bundle only', () => {
    const config: any = withZntc(expoConfig());
    const resolve = (originModulePath: string, platform: string, custom: object = {}) =>
      config.resolver.resolveRequest(
        {
          originModulePath,
          customResolverOptions: { exporting: true, ...custom },
          resolveRequest: (_: unknown, name: string) => name,
        },
        './x',
        platform,
      );
    const entry = join(root, 'index.js');
    // expo-updates lists the assets of the app without a server.
    expect(resolve(entry, 'ios')).toBe('./x');

    config.server.enhanceMiddleware(() => {}, { _config: config });
    expect(resolve(entry, 'ios')).toEqual({ type: 'empty' });
    expect(resolve(join(root, '.'), 'ios')).toBe('./x');
    expect(resolve(entry, 'web')).toBe('./x');
    expect(resolve(entry, 'ios', { environment: 'node' })).toBe('./x');
    expect(resolve(entry, 'ios', { exporting: undefined })).toBe('./x');
  });

  test('Metro keeps the web and platforms that are not listed', async () => {
    const config: any = withZntc(expoConfig(), { platforms: ['android'] });
    config.server.enhanceMiddleware(() => {}, { _config: config });
    expect(await exportWith(config, 'web')).toBe(metroAnswer);
    expect(await exportWith(config, 'ios')).toBe(metroAnswer);
  });

  test('a DOM component is reported instead of breaking the app', async () => {
    write('app/dom.tsx', "// On the web\n'use dom';\nexport default () => null;");
    try {
      const config: any = withZntc(expoConfig());
      config.server.enhanceMiddleware(() => {}, { _config: config });
      await expect(exportWith(config, 'ios')).rejects.toThrow("DOM components ('use dom')");
    } finally {
      rmSync(join(root, 'app/dom.tsx'));
    }
  });

  test('Metro does everything for React Server Components', () => {
    process.env.EXPO_USE_METRO_REQUIRE = '1';
    const warn = spyOn(console, 'warn').mockImplementation(() => {});
    try {
      const config = expoConfig();
      expect(withZntc(config)).toBe(config);
      expect(warn).toHaveBeenCalledTimes(1);
    } finally {
      warn.mockRestore();
    }
  });
});

describe('expo start', () => {
  const server = new EventEmitter();
  const upgrades: string[] = [];
  let middleware: Middleware;
  let metroBody: unknown;

  beforeAll(() => {
    server.on('upgrade', (req: { url: string }) => upgrades.push(req.url));
    const config: any = withZntc(expoConfig());
    middleware = config.server.enhanceMiddleware(
      (req: { rawBody?: string }, res: ServerResponse) => {
        metroBody = req.rawBody;
        res.end('metro');
      },
      { _config: config },
    );
  });

  const ask = (url: string, body?: string): Promise<string> =>
    new Promise((resolve, reject) => {
      const req = Object.assign(Readable.from(body === undefined ? [] : [body]), {
        url,
        method: body === undefined ? 'GET' : 'POST',
        headers: { host: 'localhost:8081' },
        socket: { server },
        complete: true,
      });
      const res = { writeHead: () => res, end: (text: string) => resolve(String(text)) };
      middleware(req as unknown as IncomingMessage, res as unknown as ServerResponse, reject);
    });

  test('a native app gets its bundle from ZNTC, the web app from Metro', async () => {
    const query = 'dev=true&transform.routerRoot=app';
    const bundle = await ask(`/index.bundle?platform=android&${query}`);
    expect(run(bundle)).toMatchObject(expected);
    // An app without a manifest asks for this path.
    expect(run(await ask(`/virtual.bundle?platform=android&${query}`))).toMatchObject(expected);
    expect(await ask(`/index.bundle?platform=web&${query}`)).toBe('metro');
    expect(await ask('/assets/src/logo.png?platform=android')).toBe('metro');

    const frame = { file: `http://localhost:8081/index.bundle?platform=android&${query}` };
    const line = bundle.split('\n').findIndex((text) => text.includes('home route')) + 1;
    const answer = JSON.parse(
      await ask(
        '/symbolicate',
        JSON.stringify({ stack: [{ ...frame, lineNumber: line, column: 90 }] }),
      ),
    );
    expect(answer.stack[0].file).toBe(join(root, 'app/index.tsx'));
    const web = JSON.stringify({ stack: [{ file: frame.file.replace('android', 'web') }] });
    expect(await ask('/symbolicate', web)).toBe('metro');
    expect(metroBody).toBe(web);
  }, 30_000);

  test('hot updates and new routes reach the native app', async () => {
    const received: string[] = [];
    const socket = Object.assign(new EventEmitter(), {
      write: (data: Buffer | string) => received.push(data.toString()),
      destroy() {},
      end() {},
      setNoDelay() {},
      setTimeout() {},
      setKeepAlive() {},
    });
    server.emit('upgrade', { url: '/hot', headers: {} }, new EventEmitter(), Buffer.alloc(0));
    const headers = { 'sec-websocket-key': 'dGhlIHNhbXBsZSBub25jZQ==', upgrade: 'websocket' };
    server.emit('upgrade', { url: '/hot?bundler=zntc', headers }, socket, Buffer.alloc(0));
    // Metro's own clients still reach Metro.
    expect(upgrades).toEqual(['/hot']);

    const until = async (text: string): Promise<void> => {
      for (let i = 0; i < 100 && !received.join().includes(text); i++) await Bun.sleep(100);
      expect(received.join()).toContain(text);
    };
    write('app/index.tsx', "export default 'edited route';");
    await until('edited route');
    write('app/added.tsx', "export default 'added route';");
    await until('hmr:reload');
    const bundle = await ask('/index.bundle?platform=android&dev=true&transform.routerRoot=app');
    expect(run(bundle).routes).toEqual(['added route', 'edited route']);
  }, 30_000);
});
