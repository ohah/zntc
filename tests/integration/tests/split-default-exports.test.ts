import { afterEach, describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

// A file that only import() opens is read by its names, whatever it exports. The entry of a user
// with nothing but a default replaces `module.exports` in CommonJS output.
const files = {
  'package.json': '{"type":"module"}',
  'main.js': `
    import own from './second.js';
    // Node lists \`module.exports\` next to the names of a CommonJS file.
    const names = (m) => Object.keys(m).filter((key) => key !== 'module.exports').sort().join();
    (async () => {
      const loaded = [
        await import('./only.js'),
        await import('./both.js'),
        await import('./again.js'),
        await import('./uses.js'),
        await import('./object.js'),
        await import('./common.cjs'),
        await import('./second.js'),
      ];
      for (const m of loaded) console.log(names(m), typeof m.default);
      const [only, both, , uses, object, common, second] = loaded;
      console.log(own(), only.default(), both.default(), uses.sum, object.default.z, common.x, second.default());
      const { default: Shape } = await import('./shape.js');
      console.log(new Shape().size);
    })();`,
  'second.js': "export default () => 'second';",
  'only.js': 'export default function only() { return 7; }',
  'both.js': 'export const a = 1;\nexport default () => 2;',
  'again.js': "export { default } from './only.js';",
  'uses.js':
    "import only from './only.js';\nimport both, { a } from './both.js';\nexport const sum = only() + both() + a;",
  'object.js': 'export default { default: 5, z: 1 };',
  'shape.js': 'export default class Shape { size = 4; }',
  'common.cjs': 'exports.x = 1;',
};

describe('files that only have a default export, with splitting', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  test.each([
    ['cjs', []],
    ['cjs', ['--minify']],
    ['cjs', ['--target=es5']],
    ['esm', []],
  ])('%s %j', async (format, more) => {
    const fixture = await createFixture(files);
    cleanup = fixture.cleanup;
    const node = (...args: string[]) => {
      const run = spawnSync('node', args, { cwd: fixture.dir, encoding: 'utf8' });
      return [run.stderr, run.stdout];
    };
    const expected = node('main.js');
    expect(expected).toEqual(['', expect.stringContaining('second 7 2 10 1 1 second\n4\n')]);
    const args = ['--bundle', 'main.js', 'second.js', '--splitting', '--platform=node'];
    args.push(`--format=${format}`, '--outdir', 'dist', ...more);
    const result = await runZntcInDir(fixture.dir, args);
    expect(result.exitCode, result.stderr).toBe(0);
    const type = format === 'esm' ? 'module' : 'commonjs';
    await Bun.write(join(fixture.dir, 'dist/package.json'), JSON.stringify({ type }));
    expect(node('dist/main.js')).toEqual(expected);
    // What the user gets from an entry stays the value itself.
    if (format === 'cjs') {
      const code = "console.log(require('./dist/second.js')())";
      expect(node('--input-type=commonjs', '-e', code)).toEqual(['', 'second\n']);
    }
  });
});
