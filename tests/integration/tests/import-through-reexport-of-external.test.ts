import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { OUTPUT_LAYOUTS, buildAndRunEntries, createFixture, runNode } from './helpers';

// `import { join } from './a.js'` 는 a.js 가 `export { join } from 'node:path'` 이면 "join is not defined" 로 끝났다.
// 중간 파일에는 그 값을 담는 변수가 없다.
const entries: Record<string, string> = {
  named: "import { join, sep } from './named.js'; console.log(join('a', 'b'), sep);",
  renamed: "import { sep as join, join as j } from './renamed.js'; console.log(join('a', 'b'), j);",
  default:
    "import path, { path as again } from './default.js'; console.log(path.join('a', 'b'), again.sep);",
  star: "import { join, sep as s } from './star.js'; console.log(join('a', 'b'), s);",
  'the own name of a file with export *':
    "import { join, sep } from './own.js'; console.log(join('a', 'b'), sep);",
  'export * as':
    "import { path } from './as.js'; console.log(path.join('a', 'b'), typeof path.sep);",
  'import, then export':
    "import { join, s, path, all } from './imported.js'; console.log(join('a', 'b'), s, path.sep, all.sep);",
  'two files':
    "import { join, sep, basename as b } from './two.js'; console.log(join('a', 'b'), sep, b('x/y'));",
  'a file with code':
    "import { join, own } from './code.js'; console.log(join('a', 'b'), own, globalThis.ran);",
  'names that are taken':
    "import { join as j } from './named.js'; const join = 1, sep = 2; console.log(j('a', 'b'), join, sep);",
  'inside of functions':
    "import { join } from './named.js'; const f = (sep) => { const inner = () => join(sep, 'b'); return inner(); }; console.log(f('a'));",
  'members of a namespace':
    "import * as n from './named.js'; import * as t from './two.js'; console.log(n.join('a', 'b'), n.sep, t.basename('x/y'), n.nothing);",
  'members behind export *':
    "import * as n from './own.js'; console.log(n.join('a', 'b'), n.sep, n.nothing, n.default);",
  'a namespace as a value':
    "import * as n from './named.js'; import * as o from './own.js'; const list = [n, o]; console.log(list.map((m) => m.join('a', 'b') + m.sep).join(), Object.keys(n).join(), 'default' in o, Object.keys(o).includes('basename'));",
  // 어느 패키지에 그 이름이 있는지는 실행해야 안다.
  'two packages behind export *':
    "import { join, fileURLToPath as f } from './both.js'; console.log(join('a', 'b'), typeof f);",
  'the namespace of two packages':
    "import * as n from './both.js'; const all = Object(n); console.log(n.join('a', 'b'), typeof all.fileURLToPath, 'sep' in all);",
  'opened with import()': "import('./named.js').then((m) => console.log(m.join('a', 'b'), m.sep));",
  'only code of the file': "import { own } from './code.js'; console.log(own, globalThis.ran);",
};
const files = {
  'named.js': "export { join, sep } from 'node:path';",
  'renamed.js': "export { join as sep, sep as join } from 'node:path';",
  'default.js': "export { default, default as path } from 'node:path';",
  'star.js': "export * from 'node:path';",
  'own.js':
    "export * from 'node:path'; export const join = (...parts) => 'own ' + parts.join('+');",
  'as.js': "export * as path from 'node:path';",
  'imported.js':
    "import path, { join, sep as s } from 'node:path'; import * as all from 'node:path'; export { join, s, path, all };",
  'two.js': "export { join } from './named.js'; export * from './star.js';",
  'both.js': "export * from 'node:url'; export * from 'node:path';",
  'code.js': "export { join } from 'node:path'; globalThis.ran = 'ran'; export const own = 'own';",
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('an import that another file takes from an external module', () => {
  for (const [name, code] of Object.entries(entries)) {
    test(name, async () => {
      const fixture = await createFixture({
        ...files,
        'package.json': '{"type":"module"}',
        'main.js': code,
      });
      cleanup = fixture.cleanup;
      const expected = (await runNode(join(fixture.dir, 'main.js'))).stdout;
      const globals = [
        '--globals=node:path=nodePath',
        '--globals=node:url=nodeUrl',
        '--banner:js=globalThis.nodePath = process.getBuiltinModule("node:path"); globalThis.nodeUrl = process.getBuiltinModule("node:url");',
      ];
      for (const [layout, format] of OUTPUT_LAYOUTS) {
        for (const args of [[], ['--minify'], ['--target=es5']]) {
          expect(
            await buildAndRunEntries(
              fixture.dir,
              ['main.js'],
              [layout, format],
              format === 'iife' || format === 'umd' ? [...args, ...globals] : args,
            ),
            [layout, format, ...args].join(' '),
          ).toEqual([expected]);
        }
      }
    });
  }
});
