import { afterAll, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
import { readFile } from 'node:fs/promises';
import { createFixture, runZntcInDir } from './helpers';

const cleanups: (() => Promise<void>)[] = [];
afterAll(() => Promise.all(cleanups.map((cleanup) => cleanup())));

async function fixture(files: Record<string, string>): Promise<string> {
  const { dir, cleanup } = await createFixture(files);
  cleanups.push(cleanup);
  return dir;
}

/** Names without a value at run time must not be left in the output. */
const erased: [source: string, output: string][] = [
  ['interface I {} export default I;', ''],
  ['type T = 1; export default T;', ''],
  ['import type { T } from "./t"; export default T;', ''],
  ['namespace N { export type T = 1 } export default N;', ''],
  ['namespace A.B { export type T = 1 } export { A };', ''],
  ['type T = 1; export = T;', ''],
  ['namespace N { export type T = 1 } export = N;', ''],
  ['import T = require("./t"); let x: T.U;', 'let x;'],
  ['namespace N { export type T = 1 } export import A = N.T;', ''],
  // The name also has a value, or lives outside this file.
  ['interface I {} const I = 1; export default I;', 'const I = 1; export default I;'],
  [
    'class C {} namespace C { export type T = 1 } export default C;',
    'class C { } export default C;',
  ],
  ['declare const D: 1; export default D;', 'export default D;'],
  ['declare const D: 1; export = D;', 'module.exports = D;'],
  ['import T = require("./t"); T();', 'const T = require("./t"); T();'],
  ['export import T = require("./t");', 'export const T = require("./t");'],
  ['namespace N { export const v = 1 } export import A = N.v;', 'export const A = N.v;'],
];

describe('names that are only types', () => {
  test('leave no reference behind', async () => {
    const dir = await fixture(
      Object.fromEntries(erased.map(([source], index) => [`case${index}.ts`, source])),
    );
    for (const [index, [source, output]] of erased.entries()) {
      const { stdout } = await runZntcInDir(dir, [`case${index}.ts`]);
      const actual = stdout.replace(/\s+/g, ' ').trim();
      if (output) expect(`${source} => ${actual}`).toEndWith(output);
      else expect(`${source} => ${actual}`).toBe(`${source} => `);
    }
  });

  for (const flags of [['--format=cjs'], ['--format=cjs', '--minify'], ['--format=esm']]) {
    test(`a bundle with default exports of types runs, ${flags.join(' ')}`, async () => {
      const dir = await fixture({
        'props.ts': 'interface Props { a: number } export const k = 1; export default Props;',
        'alias.ts': 'type T = 1; export default T;',
        'barrel.ts':
          'export { default as Props, k } from "./props"; export { default } from "./alias";',
        'entry.ts':
          'import D, { Props, k } from "./barrel"; import * as ns from "./props"; const p: Props = { a: 2 }; let d: D; console.log(p.a, k, Object.keys(ns).join());',
      });
      const name = flags.includes('--format=esm') ? 'out.mjs' : 'out.cjs';
      const build = await runZntcInDir(dir, ['--bundle', 'entry.ts', ...flags, '-o', name]);
      expect(build.exitCode).toBe(0);
      const run = spawnSync('node', [join(dir, name)], { encoding: 'utf8' });
      expect(run.stderr).toBe('');
      expect(run.stdout.trim()).toBe('2 1 k');
    });
  }

  test('verbatimModuleSyntax keeps an unused import = require()', async () => {
    const dir = await fixture({
      'entry.ts': 'import T = require("./t");',
      'tsconfig.json': '{"compilerOptions":{"verbatimModuleSyntax":true}}',
    });
    const { stdout } = await runZntcInDir(dir, ['entry.ts', '-p', 'tsconfig.json']);
    expect(stdout).toContain('require("./t")');
  });
});

describe('errors name the place', () => {
  test('invalid JSON', async () => {
    const dir = await fixture({
      'entry.js': 'import data from "./data.json"; console.log(data);',
      'data.json': '{\n  "a": 1,\n  "b": [1, 2,,]\n}\n',
    });
    const { stderr, exitCode } = await runZntcInDir(dir, ['--bundle', 'entry.js', '-o', 'out.js']);
    expect(exitCode).not.toBe(0);
    expect(stderr).toContain('data.json:3:14: Unexpected token in JSON');
  });

  test('a parameter decorator without experimentalDecorators', async () => {
    const dir = await fixture({
      'entry.ts': 'function d(...a: any[]) {}\nexport class C { m(@d x: number) {} }\n',
    });
    const { stderr, exitCode } = await runZntcInDir(dir, ['--bundle', 'entry.ts', '-o', 'out.js']);
    expect(exitCode).not.toBe(0);
    expect(stderr).toContain(
      'entry.ts:2:20: Parameter decorators are only available with experimentalDecorators',
    );
    const allowed = await runZntcInDir(dir, [
      'entry.ts',
      '--experimental-decorators',
      '-o',
      'o.js',
    ]);
    expect(allowed.exitCode).toBe(0);
    expect(await readFile(join(dir, 'o.js'), 'utf8')).toContain('__decorateParam');
  });
});

test('one bundle runs every entry, also in dev mode', async () => {
  const dir = await fixture({
    'one.js': 'import { s } from "./s.js"; console.log("one", s.n++);',
    'two.js': 'import { s } from "./s.js"; import "./one.js"; console.log("two", s.n);',
    's.js': 'console.log("shared"); export const s = { n: 1 };',
  });
  for (const flags of [[], ['--dev']]) {
    await runZntcInDir(dir, [
      '--bundle',
      'one.js',
      'two.js',
      ...flags,
      '--format=iife',
      '-o',
      'o.js',
    ]);
    const { stdout } = spawnSync('node', [join(dir, 'o.js')], { encoding: 'utf8' });
    expect(stdout.trim().split('\n')).toEqual(['shared', 'one 1', 'two 2']);
  }
});
