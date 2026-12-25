import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { OUTPUT_LAYOUTS, buildAndRunEntries, createFixture, runNode } from './helpers';

// 이름공간 객체의 멤버가 다시 이름공간일 때, `export * as` 로 내보낸 것은 복사본이어서 `outer.ns === ns` 가
// 거짓이었고, `import * as ns; export { ns }` 로 내보낸 것은 선언하지 않은 변수를 읽었다.
const files = {
  'package.json': '{"type":"module"}',
  'a.js': 'export let n = 1; export const up = () => { n++; };',
  'as.js': "export * as ns from './a.js'; export const own = 1;",
  'import.js': "import * as ns from './a.js'; export { ns }; export const own = 2;",
  // 서로를 내보내는 두 파일.
  'left.js': "export * as right from './right.js'; export const side = 'l';",
  'right.js': "export * as left from './left.js'; export const side = 'r';",
};
const mains: Record<string, string> = {
  'export * as':
    "import * as outer from './as.js'; import * as ns from './a.js'; const all = Object(outer); ns.up(); console.log(all.ns === Object(ns), all.ns.n, Object.keys(all).join());",
  'import, then export':
    "import * as outer from './import.js'; import * as ns from './a.js'; const all = Object(outer); ns.up(); console.log(all.ns === Object(ns), all.ns.n, Object.keys(all).join());",
  'a circle':
    "import * as left from './left.js'; const all = Object(left); console.log(all.right.left === all, all.right.left.right.side, all.side);",
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('a namespace inside of a namespace', () => {
  for (const [name, code] of Object.entries(mains)) {
    test(name, async () => {
      const fixture = await createFixture({ ...files, 'main.js': code });
      cleanup = fixture.cleanup;
      const expected = (await runNode(join(fixture.dir, 'main.js'))).stdout;
      expect(expected).toMatch(/^true /);
      for (const [layout, format] of OUTPUT_LAYOUTS) {
        // 나눈 출력에서는 이름공간을 쓰는 파일마다 객체가 따로 있다. 값은 그래도 같아야 한다.
        const separate = layout !== 'single';
        if (separate && name === 'a circle') continue;
        if (layout === 'preserve-modules') continue;
        const values = (text: string) => (separate ? text.replace(/^\w+ /, '') : text);
        for (const args of [[], ['--minify'], ['--target=es5']]) {
          const actual = await buildAndRunEntries(fixture.dir, ['main.js'], [layout, format], args);
          expect(actual.map(values), [layout, format, ...args].join(' ')).toEqual([
            values(expected),
          ]);
        }
      }
    });
  }
});
