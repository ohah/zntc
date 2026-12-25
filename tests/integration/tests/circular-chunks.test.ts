import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { OUTPUT_LAYOUTS, buildAndRunEntries, createFixture, runNode } from './helpers';

// `import()` 로 여는 모듈이 다른 파일과 순환하면, 그 모듈의 청크와 나머지의 청크가 서로를 불렀다. ES 모듈이 아닌
// 출력에서는 먼저 불린 청크가 상대의 빈 `exports` 를 읽어서 값이 조용히 undefined 가 되었다.
const files = {
  'package.json': '{"type":"module"}',
  'one.js':
    "import { two } from './two.js'; globalThis.order = (globalThis.order ?? '') + '1'; export const one = () => 'one ' + two; export default class One {}",
  'two.js':
    "import { one } from './one.js'; globalThis.order = (globalThis.order ?? '') + '2'; export const two = 'two'; export const both = () => one() + ' both'; export let count = 0; export const up = () => { count++; };",
  'outside.js': "import { both } from './two.js'; export const text = () => both();",
  'names.js': "export * as inner from './names2.js'; export { two as second } from './two.js';",
  'names2.js': "export * as outer from './names.js'; export const own = 3;",
};
const mains: Record<string, string> = {
  'the other file first':
    "import { both } from './two.js'; import { one } from './one.js'; console.log(both(), one(), globalThis.order); import('./one.js').then((m) => console.log(m.one(), m.one === one, typeof m.default));",
  'the opened file first':
    "import { one } from './one.js'; import { both } from './two.js'; console.log(one(), both()); import('./one.js').then((m) => console.log(m.one(), m.one === one));",
  'both files opened, one after the other':
    "import('./two.js').then(async (two) => { const one = await import('./one.js'); two.up(); console.log(two.both(), one.one(), two.count, globalThis.order); });",
  'opened from another opened file':
    "import { two } from './two.js'; console.log(two); import('./outside.js').then(async (m) => { console.log(m.text()); const { one } = await import('./one.js'); console.log(one(), globalThis.order); });",
  'namespaces in a circle':
    "import { own } from './names2.js'; import { inner } from './names.js'; console.log(own, inner.own); import('./names.js').then((m) => console.log(Object.keys(m).filter((k) => k !== 'default' && k !== 'module.exports').sort().join(), m.inner.own, m.inner.outer.second, m.inner === inner));",
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('files in a circle, one of them opened with import()', () => {
  for (const [n, [name, code]] of Object.entries(mains).entries()) {
    test(
      name,
      async () => {
        const fixture = await createFixture({ ...files, 'main.js': code });
        cleanup = fixture.cleanup;
        const expected = (await runNode(join(fixture.dir, 'main.js'))).stdout;
        expect(expected).not.toContain('undefined');
        for (const [i, [layout, format]] of OUTPUT_LAYOUTS.entries()) {
          // 프로그램들이 옵션을 나눠 맡는다.
          const args = [[], ['--minify'], ['--target=es5']][(n + i) % 3];
          expect(
            await buildAndRunEntries(fixture.dir, ['main.js'], [layout, format], args),
            [layout, format, ...args].join(' '),
          ).toEqual([expected]);
        }
      },
      60_000,
    );
  }
});
