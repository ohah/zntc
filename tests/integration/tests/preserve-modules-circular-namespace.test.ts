import { afterEach, expect, test } from 'bun:test';
import { buildAndRunEntries, createFixture } from './helpers';

// 서로를 import 하는 보존 파일은 불러온 파일의 목록에서 값을 읽는다. 아무도 쓰지 않아 출력에 없는 파일은
// 그 목록에도 없어서, 그 이름을 내보내는 것만으로 빌드가 끝났다.
let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

test('preserved CommonJS files in a circle with an unused export * as', async () => {
  const fixture = await createFixture({
    'package.json': '{"type":"module","sideEffects":false}',
    'main.js': "import { A } from './one.js'; console.log(A.n);",
    'one.js': "export * as two from './two.js'; export * as A from './a.js';",
    'two.js': "export * as one from './one.js'; export const own = 3;",
    'a.js': 'export const n = 1;',
  });
  cleanup = fixture.cleanup;
  for (const args of [[], ['--minify'], ['--target=es5']]) {
    expect(
      await buildAndRunEntries(fixture.dir, ['main.js'], ['preserve-modules', 'cjs'], args),
      args.join(),
    ).toEqual(['1']);
  }
});
