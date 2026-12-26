import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { type OutputFormat, buildAndRunEntries, createFixture, runNode } from './helpers';

// 패키지를 불러오는 문장과 다른 파일을 불러오는 문장은 출력에서 따로 모인다. 그래서 ES 모듈에서는 패키지가 모든 파일보다
// 먼저, CommonJS 에서는 모든 파일보다 나중에 실행되었다.
const files = {
  'package.json': '{"type":"module"}',
  'node_modules/pkg/package.json': '{"name":"pkg","main":"index.js"}',
  'node_modules/pkg/index.js': "console.log('pkg'); exports.p = 1;",
  'node_modules/other/package.json': '{"name":"other","main":"index.js"}',
  'node_modules/other/index.js': "console.log('other'); exports.o = 2;",
  'a.js': "console.log('a'); export const a = 1;",
  'b.js': "console.log('b'); export const b = 2;",
  'c.cjs': "console.log('c'); exports.c = 3;",
  'nested.js':
    "import './b.js'; import { o } from 'other'; import './a.js'; console.log('nested', o);",
  // 타입만 가져오는 패키지는 설치되어 있지 않다.
  'typed.ts':
    "import { b } from './b.js'; import type { T } from 'absent'; import 'pkg'; export const t: T = b as T;",
  'circle.js':
    "import { late } from './main.js'; import { p } from 'pkg'; console.log('circle', late(), p);",
};
const programs: Record<string, string> = {
  'a file before a package':
    "import './a.js'; import { p } from 'pkg'; import './b.js'; console.log(p);",
  'a package before a file':
    "import { p } from 'pkg'; import { a } from './a.js'; console.log(p, a);",
  'all in turn':
    "import './a.js'; import 'pkg'; import { c } from './c.cjs'; import { o } from 'other'; import { b } from './b.js'; console.log(c, o, b);",
  'export from':
    "export * from './a.js'; export { p } from 'pkg'; export { c } from './c.cjs'; export * from 'other'; console.log('main');",
  'in a file below': "import './nested.js'; import 'pkg'; console.log('main');",
  'a package for types only': "import { t } from './typed.ts'; console.log(t);",
  'in a circle':
    "import 'other'; import './circle.js'; import { p } from 'pkg'; export function late() { return 'late'; } console.log('main', p);",
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('preserved files load packages and files in the order of the source', () => {
  for (const [name, code] of Object.entries(programs)) {
    test(
      name,
      async () => {
        const fixture = await createFixture({ ...files, 'main.js': code });
        cleanup = fixture.cleanup;
        const expected = (await runNode(join(fixture.dir, 'main.js'))).stdout;
        for (const format of ['esm', 'cjs'] as OutputFormat[]) {
          for (const args of [[], ['--minify'], ['--target=es5']]) {
            const actual = await buildAndRunEntries(
              fixture.dir,
              ['main.js'],
              ['preserve-modules', format],
              ['--platform=node', '--external:pkg', '--external:other', ...args],
            );
            expect(actual, [format, ...args].join(' ')).toEqual([expected]);
          }
        }
      },
      60_000,
    );
  }
});
