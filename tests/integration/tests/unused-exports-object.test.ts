import { describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

/** Bundles for React Native, where every module has a wrapper, and runs the bundle. */
async function run(files: Record<string, string>, ...options: string[]) {
  const fixture = await createFixture(files);
  try {
    const built = await runZntcInDir(fixture.dir, [
      '--bundle',
      'entry.js',
      '--platform=react-native',
      '--define:__DEV__=false',
      ...options,
      '-o',
      'out.js',
    ]);
    expect(built.exitCode, built.stderr).toBe(0);
    const child = spawnSync('node', ['-e', "globalThis.global = globalThis; require('./out.js')"], {
      cwd: fixture.dir,
      encoding: 'utf8',
    });
    const code = await Bun.file(join(fixture.dir, 'out.js')).text();
    const map = Bun.file(join(fixture.dir, 'out.js.map'));
    return {
      output: child.stderr + child.stdout,
      objects: [...code.matchAll(/^var (exports_\w+) = \{\};$/gm)].map((match) => match[1]),
      code,
      map: (await map.exists()) ? await map.json() : null,
    };
  } finally {
    await fixture.cleanup();
  }
}

const VALUES = 'export let count = 1; export function next() { return ++count; } export default 5;';

describe('a module only has an exports object when something reads it', () => {
  test('imports of single names read the variables', async () => {
    const { output, objects } = await run({
      'values.js': VALUES,
      'barrel.js': "export { count, next, default as five } from './values.js';",
      'entry.js':
        "import { count, next, five } from './barrel.js'; next(); console.log(count, next(), five);",
    });
    expect(output).toBe('2 3 5\n');
    expect(objects.filter((name) => /values|barrel/.test(name!))).toEqual([]);
  });

  test.each([
    [
      'require()',
      "const values = require('./values.js'); values.next(); console.log(values.count);",
    ],
    ['import()', "import('./values.js').then((v) => { v.next(); console.log(v.count); });"],
    [
      'a namespace used as a value',
      "import * as values from './values.js'; values.next(); console.log(Object.keys(values).length - 1);",
    ],
    [
      'a cycle',
      "import { later } from './cycle.js'; export const own = 2; console.log(later());",
      { 'cycle.js': "export const later = () => require('./entry.js').own;" },
    ],
  ])('%s', async (_name, entry, files = {}) => {
    const sources = { 'values.js': VALUES, 'entry.js': entry, ...files };
    expect((await run(sources)).output).toBe('2\n');
    expect((await run(sources, '--minify')).output).toBe('2\n');
  });

  test('an object that is only read by the getters of another one', async () => {
    const chain = {
      'values.js': VALUES,
      'inner.js': "export * as values from './values.js'; export const inner = 1;",
      'outer.js': "export * from './inner.js'; export const outer = 1;",
    };
    const read = await run({
      ...chain,
      'entry.js':
        "const outer = require('./outer.js'); console.log(outer.values.next(), outer.inner);",
    });
    expect(read.output).toBe('2 1\n');
    expect(read.objects).toContain('exports_values');

    const unread = await run({
      ...chain,
      'entry.js': "import { outer, inner } from './outer.js'; console.log(outer + inner);",
    });
    expect(unread.output).toBe('2\n');
    expect(unread.objects.filter((name) => /inner|outer|values/.test(name!))).toEqual([]);
  });

  test('a passed on export reads the variable itself', async () => {
    const files = {
      'values.js': VALUES,
      'names.js': "export { next as 'next-value', default as five } from './values.js';",
      'barrel.js':
        "export * from './values.js'; export { five, 'next-value' as advance } from './names.js';",
      'entry.js': `import('./barrel.js').then((all) => {
        all.advance(); console.log(all.count, all.next(), all.five, Object.keys(all).join());
      });`,
    };
    for (const platform of ['--platform=react-native', '--platform=browser']) {
      const { output, objects } = await run(files, platform);
      expect(output).toBe('2 3 5 advance,count,five,next\n');
      expect(objects.filter((name) => /values|names|barrel/.test(name!))).toEqual([
        'exports_barrel',
      ]);
      expect((await run(files, platform, '--minify')).output).toBe(output);
    }
  });

  test('source positions after a removed object', async () => {
    const { code, map } = await run(
      {
        'values.js': '\n\nexport const a = 1;\nexport function fail() { throw new Error("x"); }\n',
        'entry.js': "import { a, fail } from './values.js';\nconsole.log(a);\nglobalThis.f = fail;",
      },
      '--sourcemap',
    );
    const { SourceMap } = await import('node:module');
    const lines = code.split('\n');
    const line = lines.findIndex((text) => text.includes('throw new Error'));
    const entry = new SourceMap(map).findEntry(line, lines[line]!.indexOf('throw'));
    expect([entry.originalSource.split('/').at(-1), entry.originalLine]).toEqual(['values.js', 3]);
  });
});
