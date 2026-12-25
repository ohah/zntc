import { afterEach, expect, test } from 'bun:test';
import { cpSync, mkdirSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

// 이름공간을 담는 내부 변수의 이름이 두 파일의 절대 경로였다. 배포한 라이브러리가 빌드한 곳을 알려 주고,
// 같은 소스가 폴더마다 다른 출력을 냈다.
const files = {
  'package.json': '{"type":"module"}',
  'src/index.js':
    "import * as a from './a.js'; import c, { x } from './c.cjs'; export * from './a.js'; export * from './deep/b.js'; export * as ns from './deep/b.js'; export const all = () => [a, Object.keys(a), c, x]; export const lazy = () => import('./lazy.js');",
  'src/a.js':
    "import * as b from './deep/b.js'; export let n = 1; export const inc = () => { n++; }; export const other = () => b; export default 4;",
  'src/deep/b.js': "export { n as m } from '../a.js'; export const deep = { k: 1 };",
  'src/lazy.js':
    "import * as b from './deep/b.js'; import d from './d.json'; export const v = [b, d]; globalThis.later = () => require('./c.cjs');",
  'src/c.cjs': "exports.x = 1; exports.file = require('./o.cjs');",
  'src/o.cjs': 'module.exports = function () { return this; };',
  'src/d.json': '{"a":1}',
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

const layouts: Record<string, string[]> = {
  single: ['-o', 'out/index.js'],
  splitting: ['--splitting', '--outdir', 'out'],
  'preserve-modules': ['--preserve-modules', '--outdir', 'out'],
};
for (const [layout, output] of Object.entries(layouts)) {
  for (const format of layout === 'preserve-modules' ? ['esm', 'cjs'] : ['esm', 'cjs', 'iife']) {
    test(`the folder of the project does not show: ${layout} ${format}`, async () => {
      const fixture = await createFixture(files);
      cleanup = fixture.cleanup;
      const copy = join(fixture.dir, 'some other', 'place');
      mkdirSync(copy, { recursive: true });
      cpSync(join(fixture.dir, 'src'), join(copy, 'src'), { recursive: true });
      cpSync(join(fixture.dir, 'package.json'), join(copy, 'package.json'));
      for (const args of [[], ['--minify'], ['--sourcemap'], ['--target=es5']]) {
        const [first, second] = await Promise.all(
          [fixture.dir, copy].map(async (dir) => {
            const built = await runZntcInDir(dir, [
              '--bundle',
              'src/index.js',
              `--format=${format}`,
              '--global-name=Lib',
              '--platform=node',
              ...output,
              ...args,
            ]);
            expect(built.exitCode, built.stderr).toBe(0);
            return Object.fromEntries(
              readdirSync(join(dir, 'out'), { recursive: true, encoding: 'utf8' })
                .filter((name) => statSync(join(dir, 'out', name)).isFile())
                .map((name) => [name, readFileSync(join(dir, 'out', name), 'utf8')]),
            );
          }),
        );
        expect(second, args.join()).toEqual(first);
        const text = Object.values(first).join('');
        expect(text).not.toContain(fixture.dir);
        expect(text).not.toContain(Buffer.from(fixture.dir).toString('hex'));
      }
    });
  }
}
