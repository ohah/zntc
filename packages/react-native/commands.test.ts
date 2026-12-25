import { afterAll, beforeAll, describe, expect, spyOn, test } from 'bun:test';
import {
  cpSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from 'node:fs';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';

type Commands = typeof import('./commands.cjs');

// The commands of a copy whose @zntc/core writes down how it was started.
let dir: string;
let commands: Commands;

beforeAll(() => {
  dir = realpathSync(mkdtempSync(join(tmpdir(), 'zntc-rn-commands-')));
  const put = (path: string, text: string) => {
    mkdirSync(dirname(join(dir, path)), { recursive: true });
    writeFileSync(join(dir, path), text);
  };
  cpSync(join(import.meta.dir, 'commands.cjs'), join(dir, 'commands.cjs'));
  const core = 'node_modules/@zntc/core';
  put(`${core}/package.json`, '{"name":"@zntc/core","main":"dist/index.cjs"}');
  put(`${core}/dist/index.cjs`, '');
  put(
    `${core}/bin/zntc.mjs`,
    `import { writeFileSync } from 'node:fs';
const [, , ...args] = process.argv;
if (args.includes('fail.js')) process.exit(3);
writeFileSync(new URL('./call.json', import.meta.url), JSON.stringify({ args, cwd: process.cwd(), env: process.env.NODE_ENV }));`,
  );
  mkdirSync(join(dir, 'app'));
  commands = createRequire(join(dir, 'x.js'))('./commands.cjs');
});

afterAll(() => rmSync(dir, { recursive: true, force: true }));

/** Parses the arguments as the React Native CLI does, and returns the call of zntc. */
async function call(name: string, ...argv: string[]) {
  const command = commands.find((candidate) => candidate.name === name)!;
  const args: Record<string, unknown> = {};
  const byFlag = new Map<string, { key: string; option: (typeof command.options)[number] }>();
  for (const option of command.options) {
    const flags = option.name.split(' <')[0]!.split(' [')[0]!.split(', ');
    const long = flags[flags.length - 1]!.replace(/^--(no-)?/, '');
    const key = long.replace(/-(.)/g, (_, char: string) => char.toUpperCase());
    for (const flag of flags) byFlag.set(flag, { key, option });
    if (flags[0]!.startsWith('--no-')) args[key] = true;
    else if (option.default !== undefined) args[key] = option.default;
  }
  for (let i = 0; i < argv.length; i++) {
    const known = byFlag.get(argv[i]!);
    if (!known) throw new Error(`error: unknown option '${argv[i]}'`);
    const { key, option } = known;
    if (option.name.startsWith('--no-')) args[key] = false;
    else if (!/[<[]/.test(option.name)) args[key] = true;
    else {
      const value = argv[++i]!;
      args[key] = option.parse ? option.parse(value, args[key] as string[]) : value;
    }
  }
  const warn = spyOn(console, 'warn').mockImplementation(() => {});
  try {
    await command.func([], { root: join(dir, 'app') }, args);
    const result = JSON.parse(
      readFileSync(join(dir, 'node_modules/@zntc/core/bin/call.json'), 'utf8'),
    );
    const warnings = warn.mock.calls.map(([message]) => String(message));
    return { ...(result as { args: string[]; cwd: string; env: string }), warnings };
  } finally {
    warn.mockRestore();
  }
}

const REQUIRED = ['--entry-file', 'index.js', '--bundle-output', 'out/main.jsbundle'];

describe('bundle', () => {
  test('defaults to a development bundle for iOS', async () => {
    const { args, cwd, env, warnings } = await call('bundle', ...REQUIRED);
    expect(args).toEqual([
      '--bundle',
      'index.js',
      '--platform=react-native',
      '--rn-platform=ios',
      `--rn-project-root=${join(dir, 'app')}`,
      `--bundle-output=${resolve('out/main.jsbundle')}`,
      '--dev',
      '--mode=development',
    ]);
    expect(cwd).toBe(join(dir, 'app'));
    expect(env).toBe('development');
    expect(warnings).toEqual([]);
  });

  test('takes what Gradle passes', async () => {
    const { args, env, warnings } = await call(
      'bundle',
      ...REQUIRED,
      '--platform',
      'android',
      '--dev',
      'false',
      '--reset-cache',
      '--assets-dest',
      'res',
      '--sourcemap-output',
      'out/packager.map',
      '--minify',
      'false',
      '--max-workers',
      '2',
    );
    expect(args.slice(3, 4)).toEqual(['--rn-platform=android']);
    expect(args.slice(6)).toEqual([
      '--max-workers=2',
      '--reset-cache',
      `--sourcemap-output=${resolve('out/packager.map')}`,
      `--assets-dest=${resolve('res')}`,
    ]);
    expect(env).toBe('production');
    expect(warnings).toEqual([]);
  });

  test('takes what react-native-xcode.sh passes', async () => {
    const { args, warnings } = await call(
      'bundle',
      ...REQUIRED,
      '--dev',
      'false',
      '--config-cmd',
      "'node' 'cli.js' config",
      '--load-config',
      '{}',
      '--asset-catalog-dest',
      'catalog',
    );
    expect(args.slice(6)).toEqual(['--minify', `--asset-catalog-dest=${resolve('catalog')}`]);
    expect(warnings).toEqual([]);
  });

  test('passes the other options on', async () => {
    const { args } = await call(
      'bundle',
      ...REQUIRED,
      '--minify',
      'true',
      '--bundle-encoding',
      'utf16le',
      '--hermes-bytecode',
      '--sourcemap-sources-root',
      '/src',
      '--sourcemap-use-absolute-path',
      '--config',
      'zntc.release.ts',
    );
    expect(args.slice(6)).toEqual([
      '--config',
      resolve('zntc.release.ts'),
      '--dev',
      '--mode=development',
      '--minify',
      '--sourcemap-sources-root=/src',
      '--sourcemap-use-absolute-path',
      '--bundle-encoding=utf16le',
      '--hermes-bytecode',
    ]);
  });

  test('warns about options that only Metro has', async () => {
    const { args, warnings } = await call(
      'bundle',
      ...REQUIRED,
      '--transformer',
      't.js',
      '--unstable-transform-profile',
      'hermes-stable',
      '--read-global-cache',
      '--resolver-option',
      'a=b',
      '--resolver-option',
      'c=d',
      '--config',
      'metro.config.js',
    );
    expect(args.slice(6)).toEqual(['--dev', '--mode=development']);
    const flags = warnings.map((message) => /--[\w-]+/.exec(message)?.[0]);
    expect(flags).toEqual([
      '--transformer',
      '--unstable-transform-profile',
      '--read-global-cache',
      '--resolver-option',
      '--config',
    ]);
  });

  test('fails with a message', async () => {
    await expect(call('bundle')).rejects.toThrow('"--entry-file <path>" is missing');
    await expect(call('bundle', '--entry-file', 'a.js')).rejects.toThrow('"--bundle-output');
    await expect(call('bundle', ...REQUIRED, '--platform', 'macos')).rejects.toThrow(
      'ZNTC bundles for ios and android, not for "macos"',
    );
    await expect(call('bundle', '--entry-file', 'fail.js', '--bundle-output', 'x')).rejects.toThrow(
      'ZNTC stopped with exit code 3',
    );
  });
});

describe('start', () => {
  test('leaves the port, the entry and the platform to the server', async () => {
    const { args, cwd, warnings } = await call('start');
    expect(args).toEqual([
      'dev',
      '--platform=react-native',
      `--rn-project-root=${join(dir, 'app')}`,
      '--host=',
    ]);
    expect(cwd).toBe(join(dir, 'app'));
    expect(warnings).toEqual([]);
  });

  test('passes the options on', async () => {
    const { args, cwd } = await call(
      'start',
      '--projectRoot',
      join(dir, 'node_modules'),
      '--host',
      '10.0.0.2',
      '--port',
      '9000',
      '--watchFolders',
      `${dir}/a,${dir}/b`,
      '--sourceExts',
      'ts,js',
      '--max-workers',
      '3',
      '--resetCache',
      '--no-interactive',
      '--https',
      '--key',
      '/key.pem',
      '--cert',
      '/cert.pem',
    );
    expect(args.slice(2)).toEqual([
      `--rn-project-root=${join(dir, 'node_modules')}`,
      '--host=10.0.0.2',
      '--max-workers=3',
      '--reset-cache',
      '--port=9000',
      `--watchFolders=${dir}/a,${dir}/b`,
      '--sourceExts=ts,js',
      '--keyfile',
      '/key.pem',
      '--certfile',
      '/cert.pem',
      '--no-interactive',
    ]);
    expect(cwd).toBe(join(dir, 'node_modules'));
  });

  test('warns about options that only Metro has, and needs a certificate for https', async () => {
    const { warnings } = await call(
      'start',
      '--assetPlugins',
      'a,b',
      '--customLogReporterPath',
      'r.js',
      '--client-logs',
    );
    expect(warnings).toHaveLength(2);
    await expect(call('start', '--https')).rejects.toThrow('"--https" needs "--key <path>"');
  });
});
