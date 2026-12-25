import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

describe('a name that a file passes on', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  beforeAll(async () => {
    fixture = await createFixture({
      'package.json': '{ "type": "module" }',
      'module.js': 'export const a = 1;',
      'common.cjs': 'exports.a = 1;',
      'passes-on.js': "export { nope } from './module.js';",
      'passes-a.js': "export { a } from './module.js'; export { b } from './common.cjs';",
      'types.ts': 'export interface T { a: number } export type U = string; export const v = 1;',
      'type-import.ts':
        "import type { T } from './types'; import { U } from './types'; export { T, U }; export const w = 2;",
      'node_modules/pkg/package.json':
        '{ "type": "module", "exports": { "types": "./i.d.ts", "default": "./i.js" } }',
      'node_modules/pkg/i.js': 'export const real = 3;',
      'node_modules/pkg/i.d.ts': 'export const real: number; export interface Options { a: 1 }',
      'typed.ts': `export { T, U, v } from './types';
        export { T as T2, U as U2, w } from './type-import';
        export { real, Options } from 'pkg';`,
      'uses-typed.ts': `import { type Options, real } from './typed';
        const options: Options = { a: 1 };
        import('./typed').then((all) => console.log(real, options.a, Object.keys(all).sort().join()));`,
    });
  });
  afterAll(() => fixture.cleanup());

  const build = async (entry: string, code: string | null, args: string[]) => {
    const file = join(fixture.dir, entry);
    if (code) await Bun.write(file, code);
    return runZntc(['--bundle', file, ...args]);
  };

  test.each([
    ['of an entry', "export { nope } from './module.js';"],
    ['of an imported file', "import { nope } from './passes-on.js'; console.log(nope);"],
    ['of a file behind import()', "import('./passes-on.js').then(console.log);"],
  ])('must exist: %s', async (_, code) => {
    for (const format of ['esm', 'cjs', 'iife']) {
      const args = [`--format=${format}`, '-o', join(fixture.dir, `missing.${format}.js`)];
      const built = await build('missing.js', code, args);
      expect(built.exitCode, format).not.toBe(0);
      expect(built.stderr.split('No matching export "nope"')).toHaveLength(2);
    }
  });

  test('can come from a CommonJS file, which is only known when it runs', async () => {
    const out = join(fixture.dir, 'known.out.mjs');
    const code = "import * as all from './passes-a.js'; console.log(all.a, all.b);";
    const built = await build('known.js', code, ['--format=esm', '-o', out]);
    expect(built.exitCode, built.stderr).toBe(0);
    expect((await runNode(out)).stdout).toBe('1 undefined');
  });

  test('is left out when it is a type', async () => {
    for (const format of ['esm', 'cjs']) {
      const out = join(fixture.dir, `typed.${format === 'esm' ? 'mjs' : 'cjs'}`);
      const built = await build('typed.ts', null, [`--format=${format}`, '-o', out]);
      expect(built.exitCode, built.stderr).toBe(0);
      const show = `${out}.show.mjs`;
      await Bun.write(
        show,
        `import * as all from ${JSON.stringify(out)};
        console.log(['real', 'v', 'w', 'T', 'T2', 'U', 'U2', 'Options'].filter((name) => name in all).join());`,
      );
      expect((await runNode(show)).stdout, format).toBe('real,v,w');
    }
    for (const args of [
      ['--format=esm'],
      ['--format=cjs'],
      ['--format=iife'],
      ['--format=esm', '--splitting'],
    ]) {
      const dir = join(fixture.dir, args.join('').replaceAll(/\W/g, ''));
      const splits = args.includes('--splitting');
      const target = splits ? ['--outdir', dir] : ['-o', join(dir, 'uses-typed.js')];
      const built = await build('uses-typed.ts', null, [...args, ...target]);
      expect(built.exitCode, built.stderr).toBe(0);
      await Bun.write(
        join(dir, 'package.json'),
        args[0] === '--format=esm' ? '{"type":"module"}' : '{}',
      );
      expect((await runNode(join(dir, 'uses-typed.js'))).stdout, args.join(' ')).toBe(
        '3 1 real,v,w',
      );
    }
  });
});
