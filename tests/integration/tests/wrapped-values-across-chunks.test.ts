import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { OUTPUT_LAYOUTS, buildAndRunEntries, createFixture, runNode } from './helpers';

// `require()` 로도 읽는 ES 모듈의 값은 그 모듈이 실행된 뒤에 정해진다. IIFE 와 UMD 청크는 다른 청크를 불러올 때
// 값을 복사해서, 함수를 가져온 쪽은 undefined 를 불렀다.
const files = {
  'package.json': '{"type":"module"}',
  'time.js':
    "export const time = () => 'time'; export let n = 1; export const up = () => { n++; }; export default class Clock { read() { return n; } }",
  'barrel.js':
    "export * from './time.js'; export { default as Clock } from './time.js'; export * as space from './time.js';",
  'lazy.js': "import { time, n } from './time.js'; export const read = () => time() + n;",
};
const programs: Record<string, string> = {
  names: "import { time, n, up } from './time.js'; up(); console.log(time(), n);",
  default: "import Clock from './time.js'; console.log(new Clock().read());",
  'members of import *':
    "import * as t from './time.js'; t.up(); console.log(t.time(), t.n, new t.default().read());",
  'names of another file':
    "import { time, n, up, Clock } from './barrel.js'; up(); console.log(time(), n, new Clock().read());",
  'a namespace of another file':
    "import { space } from './barrel.js'; space.up(); console.log(space.time(), space.n, Object.keys(space).length);",
  'export from':
    "export { time, n } from './barrel.js'; import { up, n as now } from './barrel.js'; up(); console.log(now);",
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('values of a file that require() reads, in another chunk', () => {
  for (const [n, [name, code]] of Object.entries(programs).entries()) {
    test(
      name,
      async () => {
        const fixture = await createFixture({
          ...files,
          'main.js': `${code} globalThis.later = () => require('./time.js'); import('./lazy.js').then((m) => console.log(m.read()));`,
        });
        cleanup = fixture.cleanup;
        // `require` 는 부르지 않으므로 Node 에서도 실행된다.
        const expected = (await runNode(join(fixture.dir, 'main.js'))).stdout;
        for (const [i, layout] of OUTPUT_LAYOUTS.entries()) {
          const args = [[], ['--minify'], ['--target=es5']][(n + i) % 3];
          expect(
            await buildAndRunEntries(fixture.dir, ['main.js'], layout, args),
            [...layout, ...args].join(' '),
          ).toEqual([expected]);
        }
      },
      30_000,
    );
  }
});
