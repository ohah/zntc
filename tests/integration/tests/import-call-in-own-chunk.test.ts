import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { OUTPUT_LAYOUTS, buildAndRunEntries, createFixture, runNode } from './helpers';

// `import()` 가 여는 파일이 부르는 파일과 같은 청크에 있으면, 그 파일이 직접 선언한 이름만 값으로 복사해서 주었다.
// 다른 파일의 이름을 내보내는 것은 빠지고, 나중에 바뀐 값은 보이지 않았다.
const files = {
  'package.json': '{"type":"module"}',
  'count.js':
    "export let n = 0; export const up = () => ++n; export { few as many } from './few.js';",
  'few.js': 'export const few = 3;',
};
const programs: Record<string, string> = {
  'an entry opens itself':
    "import { up } from './count.js'; export * from './count.js'; export * as space from './count.js'; export let own = 1; import('./main.js').then((m) => { up(); own = 2; console.log(Object.keys(m).join(), m.n, m.own, m.many, m.space.n); });",
  'a file below opens the entry':
    "import { open } from './open.js'; export { few } from './few.js'; export let own = 1; open().then((m) => { own = 2; console.log(Object.keys(m).join(), m.own, m.few); });",
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('import() of a file in the same chunk', () => {
  for (const [name, code] of Object.entries(programs)) {
    test(
      name,
      async () => {
        const fixture = await createFixture({
          ...files,
          'main.js': code,
          'open.js': "export const open = () => import('./main.js');",
        });
        cleanup = fixture.cleanup;
        const expected = (await runNode(join(fixture.dir, 'main.js'))).stdout;
        for (const [layout, format] of OUTPUT_LAYOUTS) {
          if (layout === 'preserve-modules') continue;
          for (const args of [[], ['--minify'], ['--target=es5']]) {
            const actual = await buildAndRunEntries(
              fixture.dir,
              ['main.js'],
              [layout, format],
              args,
            );
            expect(actual, [layout, format, ...args].join(' ')).toEqual([expected]);
          }
        }
      },
      60_000,
    );
  }
});
