import { afterEach, describe, expect, test } from 'bun:test';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// 엔트리가 외부 모듈의 이름을 그대로 내보내면 ES 모듈 출력은 선언하지 않은 이름을 내보내거나, 안쪽 파일의
// `export *` 까지 밖으로 새어 나왔다.
const library = {
  'package.json': '{"type":"module"}',
  'index.js':
    "export { join as j, default as path } from 'node:path'; export * as url from 'node:url'; export { sep as slash } from './inner.js'; const sep = 'mine'; const join = () => sep; export { sep, join };",
  'inner.js': "export * from 'node:path'; export const hidden = 1;",
  'star.js': "export * from './inner.js'; export const own = 2;",
  'chosen.js': "export { basename } from './both.js'; export const own = 3;",
  'both.js': "export * from 'node:url'; export * from 'node:path';",
};
const uses: Record<string, string> = {
  index:
    "console.log(Object.keys(m).filter((k) => k !== 'default' && k !== 'module.exports').sort().join(), m.j('a', 'b'), m.path.sep, typeof m.url.fileURLToPath, m.slash, m.join());",
  star: "console.log(m.own, m.hidden, m.join('a', 'b'), m.sep);",
  chosen:
    "console.log(Object.keys(m).filter((k) => k !== 'default' && k !== 'module.exports').sort().join(), m.basename('x/y'));",
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('a library that passes on names of an external module', () => {
  for (const [entry, use] of Object.entries(uses)) {
    test(
      entry,
      async () => {
        const fixture = await createFixture(library);
        cleanup = fixture.cleanup;
        const user = join(fixture.dir, 'user.js');
        writeFileSync(user, `import * as m from './${entry}.js'; ${use}`);
        const expected = (await runNode(user)).stdout;
        for (const format of ['esm', 'cjs']) {
          for (const layout of ['-o', '--splitting', '--preserve-modules']) {
            // Node 는 ES 모듈인 외부 패키지의 이름을 CommonJS 파일의 글에서 알아내지 못한다.
            for (const args of [[], ['--minify'], ['--target=es5']]) {
              const out = join(fixture.dir, 'out');
              const built = await runZntc([
                '--bundle',
                join(fixture.dir, `${entry}.js`),
                `--format=${format}`,
                '--platform=node',
                ...(layout === '-o' ? ['-o', join(out, `${entry}.js`)] : [layout, '--outdir', out]),
                ...args,
              ]);
              expect(built.exitCode, built.stderr).toBe(0);
              writeFileSync(
                join(out, 'package.json'),
                `{"type":"${format === 'esm' ? 'module' : 'commonjs'}"}`,
              );
              const load =
                format === 'esm'
                  ? `import * as m from './${entry}.js';`
                  : `const m = require('./${entry}.js');`;
              const file = join(out, format === 'esm' ? 'user.mjs' : 'user.cjs');
              writeFileSync(file, `${load} ${use}`);
              expect((await runNode(file)).stdout, [format, layout, ...args].join(' ')).toBe(
                expected,
              );
            }
          }
        }
      },
      60_000,
    );
  }
});
