import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { OUTPUT_LAYOUTS, buildAndRunEntries, createFixture, runNode } from './helpers';

// 다른 파일의 `let` 을 읽으면 언제나 지금 값이 나온다. CommonJS 와 IIFE 의 청크는 불러올 때의 값을 복사해서, 나중에
// 바뀐 값을 보지 못했다.
const files = {
  'package.json': '{"type":"module"}',
  'count.js': [
    'export let n = 0; export const up = () => ++n; export { n as default };',
    'export let late; export const set = (value) => { late = value; };',
    "export function f() { return 'old'; } export const swap = () => { f = () => 'new'; };",
  ].join('\n'),
  'barrel.js':
    "export * from './count.js'; export * as space from './count.js'; export { n as renamed } from './count.js';",
  'reads.js': "export { n, up } from './count.js'; export { space } from './barrel.js';",
  'other.js':
    "import * as all from './barrel.js'; import count from './count.js'; globalThis.all = [all, count]; console.log('other');",
  'second.js': "export let seen = 0; export const see = () => { seen++; }; console.log('second');",
};
const programs: Record<string, string> = {
  names:
    "import { n, up, late, set, f, swap } from './count.js'; up(); set('late'); swap(); console.log(n, late, f());",
  default: "import count, { up } from './count.js'; up(); console.log(count);",
  'members of import *':
    "import * as c from './count.js'; c.up(); c.set(3); c.swap(); console.log(c.n, c.late, c.f(), c.default);",
  'names of another file':
    "import { renamed, n, up } from './barrel.js'; up(); console.log(renamed, n);",
  'a namespace of another file':
    "import { space } from './barrel.js'; space.up(); const all = { ...space }; console.log(space.n, all.n);",
  'inside functions and objects':
    "import { n, up } from './count.js'; const read = (a) => ({ n, a }); up(); console.log(read(1), `${n}`, typeof n);",
  'export from, behind import()':
    "import('./reads.js').then((m) => { m.up(); m.space.up(); console.log(m.n, m.space.n); });",
  'another entry':
    "import { seen, see } from './second.js'; see(); console.log(seen); import('./second.js').then((m) => console.log(m.seen));",
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('a value that changes later, in another chunk', () => {
  for (const [name, code] of Object.entries(programs)) {
    test(
      name,
      async () => {
        const fixture = await createFixture({ ...files, 'main.js': code });
        cleanup = fixture.cleanup;
        const expected = (await runNode(join(fixture.dir, 'main.js'))).stdout;
        for (const [layout, format] of OUTPUT_LAYOUTS) {
          if (layout === 'single') continue;
          // 스크립트가 다른 엔트리를 읽으려면 페이지가 그 스크립트를 먼저 불러야 한다.
          if (name === 'another entry' && !/^(esm|cjs)$/.test(format)) continue;
          for (const args of [[], ['--minify'], ['--target=es5']]) {
            const entries = ['main.js', 'other.js', 'second.js'];
            const actual = await buildAndRunEntries(fixture.dir, entries, [layout, format], args);
            expect(actual, [layout, format, ...args].join(' ')).toEqual([
              expected,
              'other',
              'second',
            ]);
          }
        }
      },
      60_000,
    );
  }
});
