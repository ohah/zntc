import { afterEach, expect, test } from 'bun:test';
import { join } from 'node:path';
import { buildAndRunEntries, createFixture, runNode } from './helpers';

// `--minify` 와 낮은 타겟은 이웃한 `export const` 를 한 문장으로 합친다. 보존된 CommonJS 파일에서
// `import * as ns` 로 읽으면 첫 이름만 남고, 나머지는 선언만 있는 변수라 조용히 `undefined` 였다.
let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

test('every name of joined declarations can be read through a namespace', async () => {
  const fixture = await createFixture({
    'package.json': '{"type":"module"}',
    'a.js':
      'export let count = 0; export let last = 1; export const up = () => { count++; }; export const add = (n) => n + 1; export var x = 5; export var y = { z: 6 }; const own = 7; const more = 8; export { own, more as renamed };',
    'again.js': "export * from './a.js';",
    'main.js':
      "import * as A from './a.js'; import * as B from './again.js'; import { y as named } from './a.js'; A.up(); console.log(A.count, A.last, A.add(1), A.x, A.y.z, A.own, A.renamed, B.count, B.add(2), B.y === named, Object.values(A).length);",
  });
  cleanup = fixture.cleanup;
  const expected = (await runNode(join(fixture.dir, 'main.js'))).stdout;
  expect(expected).toBe('1 1 2 5 6 7 8 1 3 true 8');
  for (const format of ['cjs', 'esm'] as const) {
    for (const args of [[], ['--minify'], ['--minify-syntax'], ['--target=es5']]) {
      expect(
        await buildAndRunEntries(fixture.dir, ['main.js'], ['preserve-modules', format], args),
        [format, ...args].join(' '),
      ).toEqual([expected]);
    }
  }
});
