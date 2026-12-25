import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { buildAndRunEntries, createFixture, runNode } from './helpers';

// Node 는 CommonJS 파일을 `import()` 로 열면 `default` 에 `exports` 전체를 넣고 값은 그때의 것을 복사한다. 보존된
// CommonJS 파일을 그대로 `import()` 로 열면 원본과 다른 값이 나온다.
const files = {
  'package.json': '{"type":"module"}',
  'lazy.js': 'export default () => "called"; export let n = 0; export const up = () => { n++; };',
  'only-default.js': 'export default class Only {}',
  'named.js':
    "export const own = 1; export * from './lazy.js'; export { default as call } from './lazy.js';",
  'folder/deep.js': "export { default, up, n } from '../lazy.js';",
};
const programs: Record<string, string> = {
  'default and a changing value':
    "import('./lazy.js').then((m) => { m.up(); console.log(m.default(), m.n); });",
  'nothing but a default':
    "import('./only-default.js').then((m) => console.log(typeof m.default));",
  'names of another file':
    "import('./named.js').then((m) => { m.up(); console.log(m.own, m.call(), m.n, 'default' in m && typeof m.default); });",
  'a file in a folder': "import('./folder/deep.js').then((m) => console.log(m.default(), m.n));",
  'two calls of one path':
    "Promise.all([import('./lazy.js'), import('./lazy.js')]).then(([a, b]) => { a.up(); console.log(a === b, b.n, b.default()); });",
  'a static and a dynamic import':
    "import { n, up } from './lazy.js'; up(); import('./lazy.js').then((m) => { m.up(); console.log(n, m.n, m.default()); });",
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('import() in preserved CommonJS files', () => {
  for (const [name, code] of Object.entries(programs)) {
    test(
      name,
      async () => {
        const fixture = await createFixture({ ...files, 'main.js': code });
        cleanup = fixture.cleanup;
        const expected = (await runNode(join(fixture.dir, 'main.js'))).stdout;
        for (const args of [[], ['--minify']]) {
          expect(
            await buildAndRunEntries(fixture.dir, ['main.js'], ['preserve-modules', 'cjs'], args),
            args.join(' '),
          ).toEqual([expected]);
        }
      },
      20_000,
    );
  }
});
