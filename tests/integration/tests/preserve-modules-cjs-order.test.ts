import { afterEach, expect, test } from 'bun:test';
import { join } from 'node:path';
import { type OutputFormat, buildAndRunEntries, createFixture, runNode } from './helpers';

// 보존된 CommonJS 파일은 본문을 함수로 감싼다. import 하는 파일은 그 함수를 자기 import 가 모두 실행된 뒤에야 부를
// 수 있어서, 사이에 있는 CommonJS 파일이 늘 마지막에 실행됐다.
const files = {
  'package.json': '{"type":"module"}',
  'a.js': "console.log('a'); export const a = 1;",
  'b.js': "console.log('b');",
  'c.js': "import './b.js'; console.log('c');",
  'e.js': "console.log('e');",
  'g.js': "console.log('g');",
  'f.cjs': "console.log('f'); exports.f = 1; exports.late = () => require('./late.cjs').late;",
  'late.cjs': "console.log('late'); exports.late = 2;",
  'd.js':
    "import './e.js'; import './g.js'; import f from './f.cjs'; import { a } from './a.js'; console.log('d', f.f, a); export const d = f;",
  // 서로를 require() 하는 두 파일.
  'ring1.cjs': "console.log('ring1'); exports.one = 1; exports.two = require('./ring2.cjs').two;",
  'ring2.cjs': "console.log('ring2', require('./ring1.cjs').one); exports.two = 2;",
};
const programs: Record<string, string> = {
  'between ES modules':
    "import './c.js'; import { d } from './d.js'; console.log('main', d.f, d.late());",
  'without names': "import './f.cjs'; import './a.js'; console.log('main');",
  'through export from':
    "export { f } from './f.cjs'; import './a.js'; import { d } from './d.js'; console.log('main', d.f);",
  'files that require each other':
    "import './a.js'; import ring from './ring1.cjs'; console.log('main', ring.two);",
  'a file that is required, too':
    "import read from './read.cjs'; console.log('main'); console.log(read().f);",
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

for (const [name, code] of Object.entries(programs)) {
  test(`preserved CommonJS files run at their place: ${name}`, async () => {
    const fixture = await createFixture({
      ...files,
      'read.cjs': "module.exports = () => require('./f.cjs');",
      'main.js': code,
    });
    cleanup = fixture.cleanup;
    const expected = (await runNode(join(fixture.dir, 'main.js'))).stdout;
    for (const format of ['esm', 'cjs'] as OutputFormat[]) {
      for (const args of [[], ['--minify']]) {
        expect(
          await buildAndRunEntries(fixture.dir, ['main.js'], ['preserve-modules', format], args),
          [format, ...args].join(' '),
        ).toEqual([expected]);
      }
    }
  });
}
