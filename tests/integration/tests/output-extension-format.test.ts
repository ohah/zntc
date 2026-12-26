import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { existsSync } from 'node:fs';
import { join } from 'node:path';
import { buildSync, close, init, transpile } from '../../../packages/core/index';
import { createFixture, runNode, runZntcInDir } from './helpers';

// Node reads .mjs and .cjs in one way only. Without a format, the name of the output decides.
describe('the extension of the output file', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  const at = (name: string) => join(fixture.dir, name);
  beforeAll(async () => {
    init(process.env.ZNTC_NAPI_PATH);
    fixture = await createFixture({
      'package.json': '{ "type": "commonjs" }',
      'tsconfig.json': '{ "compilerOptions": { "module": "commonjs" } }',
      'main.js': `import { sep } from 'node:path'; import { own } from './own.js'; console.log(typeof sep, own); export { own };`,
      'own.js': 'export const own = 1;',
      'single.js': `import { sep } from 'node:path'; console.log(typeof sep, 1); export const own = 1;`,
      'wait.js': 'console.log(await 1);',
      'wait.mts': 'export const own: number = await 1;',
      'chunks.js': `import('./own.js').then(({ own }) => console.log('string', own));`,
    });
  });
  afterAll(async () => {
    close();
    await fixture.cleanup();
  });

  for (const [name, bin] of [
    ['native', 'zig'],
    ['npm', 'js'],
  ] as const) {
    const cli = (args: string[]) => runZntcInDir(fixture.dir, args, { bin });
    for (const [extension, format] of [
      ['.mjs', 'esm'],
      ['.cjs', 'cjs'],
    ]) {
      const other = format === 'esm' ? 'cjs' : 'esm';

      test.each([['--bundle', 'main.js'], ['single.js']])(
        `${name} CLI: %s %s -o out${extension}`,
        async (...args) => {
          for (const platform of ['node', 'browser', 'neutral']) {
            const out = at(`${name}-${args.length}-${platform}${extension}`);
            const flags = args.slice(0, -1).filter(Boolean);
            const entry = at(args.findLast(Boolean)!);
            const external = flags.length ? ['--external', 'node:path'] : [];
            const built = await cli([
              ...flags,
              entry,
              `--platform=${platform}`,
              ...external,
              '-o',
              out,
            ]);
            expect(built.exitCode, built.stderr).toBe(0);
            expect(built.stderr).not.toContain('arning');
            expect((await runNode(out)).stdout).toBe('string 1');
          }
        },
      );

      test.each([['--bundle'], []])(
        `${name} CLI: a format that does not fit ${extension} is written with a warning %s`,
        async (...flags) => {
          const out = at(`${name}-other-${flags.length}${extension}`);
          const args = [...flags.filter(Boolean), at('own.js'), `--format=${other}`, '-o', out];
          const built = await cli(args);
          expect(built.exitCode, built.stderr).toBe(0);
          expect(built.stderr).toContain('arning');
          expect(built.stderr).toContain(extension);
          const text = await Bun.file(out).text();
          expect(/^export /m.test(text)).toBe(other === 'esm');
        },
      );
    }

    test(`${name} CLI: --out-extension decides for several files`, async () => {
      const out = at(`${name}-chunks`);
      const args = ['--bundle', at('chunks.js'), '--splitting', '--platform=node', '--outdir', out];
      const built = await cli([...args, '--out-extension:.js=.mjs']);
      expect(built.exitCode, built.stderr).toBe(0);
      expect((await runNode(join(out, 'chunks.mjs'))).stdout).toBe('string 1');
    });

    test(`${name} CLI: a CommonJS file cannot wait at its top level`, async () => {
      const out = at(`${name}-wait.cjs`);
      for (const file of ['wait.js', 'wait.mts']) {
        const single = await cli([at(file), '-o', out]);
        expect(single.exitCode).not.toBe(0);
        expect(single.stderr).toContain('ends with .cjs');
      }
      const lowered = await cli([at('wait.js'), '--target=es2020', '-o', out]);
      expect(lowered.exitCode, lowered.stderr).toBe(0);
      expect((await runNode(out)).stdout).toBe('1');
      // A bundle can: module.exports is a promise.
      const bundle = await cli(['--bundle', at('wait.js'), '--platform=node', '-o', out]);
      expect(bundle.exitCode, bundle.stderr).toBe(0);
      expect((await runNode(out)).stdout).toBe('1');
    });
  }

  test('build() and transpile()', async () => {
    const text = (options: object) => {
      const result = buildSync({ entryPoints: [at('own.js')], write: false, ...options });
      return [result.outputFiles[0].text, result.warnings.length] as const;
    };
    expect(text({ outfile: at('a.mjs') })).toEqual([expect.stringMatching(/^export /m), 0]);
    expect(text({ outfile: at('a.cjs') })).toEqual([expect.stringContaining('exports'), 0]);
    expect(text({ outfile: at('a.js') })[0]).toMatch(/^export /m);
    expect(text({ outfile: at('a.cjs'), format: 'esm' })).toEqual([
      expect.stringMatching(/^export /m),
      1,
    ]);
    expect(text({ outfile: at('a.cjs'), format: 'iife' })[1]).toBe(0);
    expect(existsSync(at('a.cjs'))).toBe(false);

    // Without a format nobody has a use for the name. One of several outputs can have it.
    expect(text({ globalName: 'App' })).toEqual([expect.stringMatching(/^export /m), 1]);
    expect(text({ globals: { react: 'React' } })[1]).toBe(1);
    expect(text({ globalName: 'App', format: 'esm' })[1]).toBe(0);
    expect(text({ globalName: 'App', format: 'iife' })).toEqual([
      expect.stringContaining('App'),
      0,
    ]);

    const source = 'export const own = 1;';
    expect(transpile(source, { outfile: 'a.cjs' }).code).toContain('(exports,"own"');
    expect(transpile(source, { outfile: 'a.cjs', format: 'esm' }).code).toContain(
      'export const own',
    );
    expect(transpile(source, { outfile: 'a.mjs' }).code).toContain('export const own');
  });
});
