import { describe, expect, test } from 'bun:test';
import { mkdir, realpath } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { createFixture, runNode, runZntcInDir } from './helpers';

// Node 는 CommonJS 파일에 `__filename` 과 `__dirname` 을 주지만 ES 모듈에는 주지 않는다. Node 용 `esm` 으로 만든 번들은
// 그 이름을 그대로 두어서 "__filename is not defined in ES module scope" 로 멈췄다(typescript 가 그 예다).
const files: Record<string, string> = {
  'entry.mjs': `
    import paths from './paths.cjs';
    import { own } from './own.cjs';
    import { mixed } from './mixed.js';
    console.log(JSON.stringify({ ...paths, own, mixed }));`,
  'paths.cjs': `
    const { join } = require('path');
    function inner(__dirname) { return __dirname; }
    module.exports = {
      __filename,
      dir: join(__dirname, 'x'),
      types: typeof __filename + typeof __dirname,
      key: { __dirname: 1 }.__dirname,
      inner: inner('argument'),
    };`,
  'own.cjs': "var __dirname = 'own'; exports.own = __dirname;",
  // No package.json says that this is an ES module.
  'mixed.js': "import 'node:fs'; export const mixed = __dirname;",
};

async function build(args: string[], check: (dir: string) => Promise<void>, input = files) {
  const fixture = await createFixture(input);
  try {
    const dir = await realpath(fixture.dir);
    await mkdir(join(dir, 'out'));
    const built = await runZntcInDir(dir, ['--bundle', 'entry.mjs', '--platform=node', ...args]);
    expect(built.exitCode, built.stderr).toBe(0);
    await check(dir);
  } finally {
    await fixture.cleanup();
  }
}

describe('__filename and __dirname in a bundle for Node', () => {
  for (const variant of [[], ['--minify'], ['--target=es5']]) {
    for (const [format, out] of [
      ['esm', 'out/bundle.mjs'],
      ['cjs', 'out/bundle.cjs'],
    ] as const) {
      test([format, ...variant].join(' '), () =>
        build([`--format=${format}`, ...variant, '-o', out], async (dir) => {
          const { stdout } = await runNode(join(dir, out));
          expect(JSON.parse(stdout)).toEqual({
            __filename: join(dir, out),
            dir: join(dir, 'out/x'),
            types: 'stringstring',
            key: 1,
            inner: 'argument',
            own: 'own',
            mixed: join(dir, 'out'),
          });
        }),
      );
    }
  }

  test('a chunk has its own path', () =>
    build(
      ['--format=esm', '--splitting', '--outdir', 'out'],
      async (dir) => {
        const { stdout } = await runNode(join(dir, 'out/entry.js'));
        expect(dirname(stdout)).toBe(join(dir, 'out'));
        expect(stdout).not.toContain('entry');
      },
      {
        'package.json': '{ "type": "module" }',
        'entry.mjs': "import('./lazy.cjs').then(({ file }) => console.log(file));",
        'lazy.cjs': 'exports.file = __filename;',
      },
    ));

  test('a define wins, and an ES module keeps what Node does not have', () =>
    build(
      ['--format=esm', '--define:__dirname="given"', '-o', 'out/bundle.mjs'],
      async (dir) => {
        const { stdout } = await runNode(join(dir, 'out/bundle.mjs'));
        expect(stdout).toBe('given undefined');
      },
      {
        'entry.mjs': "import { dir } from './dir.cjs'; console.log(dir, typeof __filename);",
        'dir.cjs': 'exports.dir = __dirname;',
      },
    ));
});
