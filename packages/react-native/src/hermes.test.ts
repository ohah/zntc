import { afterEach, beforeEach, describe, expect, test } from 'bun:test';
import { chmodSync, mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';

import { compileHermesBytecode, findHermesCompiler } from './hermes.ts';

const BINARY = {
  darwin: 'osx-bin/hermesc',
  linux: 'linux64-bin/hermesc',
  win32: 'win64-bin/hermesc.exe',
}[process.platform as 'darwin' | 'linux' | 'win32'];
const ENV = ['HERMES_CLI_PATH', 'REACT_NATIVE_OVERRIDE_HERMES_DIR'];

let root: string;
let saved: Array<string | undefined>;

beforeEach(() => {
  root = realpathSync(mkdtempSync(join(tmpdir(), 'zntc-hermes-test-')));
  saved = ENV.map((name) => process.env[name]);
  for (const name of ENV) delete process.env[name];
});

afterEach(() => {
  ENV.forEach((name, i) => {
    if (saved[i] === undefined) delete process.env[name];
    else process.env[name] = saved[i];
  });
  rmSync(root, { recursive: true, force: true });
});

function put(path: string, text = ''): string {
  const file = join(root, path);
  mkdirSync(dirname(file), { recursive: true });
  writeFileSync(file, text);
  return file;
}

function reactNative(version: string): string {
  put('node_modules/react-native/package.json', JSON.stringify({ name: 'react-native', version }));
  return 'node_modules/react-native';
}

describe('findHermesCompiler', () => {
  test('the compiler inside React Native, although 0.82 depends on an empty hermes-compiler', () => {
    const rn = reactNative('0.82.1');
    put('node_modules/hermes-compiler/package.json', '{}');
    put(`node_modules/hermes-compiler/hermesc/${BINARY}`);
    const own = put(`${rn}/sdks/hermesc/${BINARY}`);
    expect(findHermesCompiler(root)).toBe(own);
  });

  test('the package that this React Native depends on, not another one of the app', () => {
    const rn = reactNative('0.85.0');
    put('node_modules/hermes-compiler/package.json', '{}');
    put(`node_modules/hermes-compiler/hermesc/${BINARY}`);
    put(`${rn}/node_modules/hermes-compiler/package.json`, '{}');
    const own = put(`${rn}/node_modules/hermes-compiler/hermesc/${BINARY}`);
    expect(findHermesCompiler(root)).toBe(own);
  });

  test('a Hermes that was built from source comes first', () => {
    const rn = reactNative('0.85.0');
    put(`${rn}/sdks/hermesc/${BINARY}`);
    const built = put(`${rn}/ReactAndroid/hermes-engine/build/hermes/bin/hermesc`);
    expect(findHermesCompiler(root)).toBe(built);
    process.env.REACT_NATIVE_OVERRIDE_HERMES_DIR = join(root, 'hermes');
    expect(findHermesCompiler(root)).toBe(built);
    const override = put('hermes/build/bin/hermesc');
    expect(findHermesCompiler(root)).toBe(override);
  });

  test('HERMES_CLI_PATH wins, and has to exist', () => {
    reactNative('0.85.0');
    process.env.HERMES_CLI_PATH = 'tools/hermesc';
    expect(() => findHermesCompiler(root)).toThrow(
      `HERMES_CLI_PATH points to ${join(root, 'tools/hermesc')}, which does not exist`,
    );
    const custom = put('tools/hermesc');
    expect(findHermesCompiler(root)).toBe(custom);
  });

  test('without React Native', () => {
    expect(() => findHermesCompiler(root)).toThrow(`react-native is not installed in ${root}`);
  });

  test('without a compiler the error names the version and every place', () => {
    const rn = reactNative('0.85.0');
    let message = '';
    try {
      findHermesCompiler(root);
    } catch (err) {
      message = (err as Error).message;
    }
    expect(message).toContain('hermesc was not found for react-native 0.85.0');
    expect(message).toContain(join(root, rn, 'sdks/hermesc', BINARY));
    expect(message).toContain('HERMES_CLI_PATH');
  });
});

describe.skipIf(process.platform === 'win32')('compileHermesBytecode', () => {
  /** A hermesc that writes down how it was called. */
  function fakeCompiler(body = ''): void {
    process.env.HERMES_CLI_PATH = put(
      'hermesc',
      `#!/bin/sh
${body}
out=; for a; do [ "$out" = next ] && out=$a; [ "$a" = -out ] && out=next; done
echo "$@" > "$out"
echo '{"version":3,"sources":["bundle.js"],"names":[],"mappings":"AAAA"}' > "$out.map"
`,
    );
    chmodSync(process.env.HERMES_CLI_PATH, 0o755);
  }

  test('optimizes, and asks for a source map only when there is one to compose', async () => {
    reactNative('0.85.0');
    fakeCompiler();
    const args = async (input: { map?: string; dev?: boolean }) =>
      String((await compileHermesBytecode({ projectRoot: root, code: '1', ...input })).bytecode);
    expect(await args({})).toMatch(/^-w -emit-binary -max-diagnostic-width=80 -O -out \S+ \S+\n$/);
    expect(await args({ dev: true })).toContain(' -Og ');
  });

  test('the map is composed by the script of the project and keeps the debug id', async () => {
    const rn = reactNative('0.85.0');
    fakeCompiler();
    put(
      `${rn}/scripts/compose-source-maps.js`,
      `const fs = require('fs');
const [bundle, compiler, flag, out] = process.argv.slice(2);
const read = (file) => JSON.parse(fs.readFileSync(file, 'utf8'));
fs.writeFileSync(out, JSON.stringify({ version: 3, sources: read(bundle).sources, from: read(compiler).sources, flag }));`,
    );
    const { map } = await compileHermesBytecode({
      projectRoot: root,
      code: '1',
      map: '{"version":3,"sources":["App.tsx"],"names":[],"mappings":"","debugId":"an-id"}',
    });
    expect(JSON.parse(map!)).toEqual({
      version: 3,
      sources: ['App.tsx'],
      from: ['bundle.js'],
      flag: '-o',
      debugId: 'an-id',
    });
  });

  test('a failing compiler is quoted', async () => {
    reactNative('0.85.0');
    fakeCompiler('echo "bundle.js:1:1: error: no" >&2; exit 2');
    await expect(compileHermesBytecode({ projectRoot: root, code: '(' })).rejects.toThrow(
      'hermesc failed: bundle.js:1:1: error: no',
    );
  });
});
