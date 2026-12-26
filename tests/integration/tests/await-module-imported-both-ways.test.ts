import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { OUTPUT_LAYOUTS, buildAndRunEntries, createFixture, runNode } from './helpers';

// top-level await 가 있는 파일을 import 와 `import()` 로 함께 쓰면 그 파일은 함수로 감싸진다. IIFE 한 파일에서는 그
// 함수가 끝나기를 기다리지 않아, import 로 읽은 값이 undefined 였다.
const files = {
  'package.json': '{"type":"module"}',
  'slow.js':
    "export const v = await new Promise((done) => setTimeout(() => done(3), 10)); export default 'slow'; console.log('slow runs');",
  'middle.js': "export { v } from './slow.js'; export const m = 'middle';",
};
const programs: Record<string, string> = {
  'by name':
    "import { v } from './slow.js'; console.log(v); import('./slow.js').then((m) => console.log(m.v, m.default));",
  'as a namespace':
    "import * as all from './slow.js'; console.log(all.v, all.default); import('./slow.js').then((m) => console.log(m.v));",
  'through another file':
    "import { v, m } from './middle.js'; console.log(v, m); import('./slow.js').then((m) => console.log(m.v));",
  'for its effect':
    "import './slow.js'; console.log('main'); import('./slow.js').then((m) => console.log(m.v));",
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('a file with top-level await that is imported and opened with import()', () => {
  for (const [name, code] of Object.entries(programs)) {
    test(
      name,
      async () => {
        const fixture = await createFixture({ ...files, 'main.js': code });
        cleanup = fixture.cleanup;
        const expected = (await runNode(join(fixture.dir, 'main.js'))).stdout;
        for (const layout of OUTPUT_LAYOUTS) {
          for (const args of [[], ['--minify']]) {
            const actual = await buildAndRunEntries(fixture.dir, ['main.js'], layout, args);
            expect(actual, [...layout, ...args].join(' ')).toEqual([expected]);
          }
        }
      },
      60_000,
    );
  }
});
