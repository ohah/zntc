import { afterEach, describe, expect, test } from 'bun:test';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// 보존된 CJS 파일은 `export *` 로 받은 이름마다 선언만 두고 값을 넣지 않았다. 그래서 라이브러리의
// index.js 가 `export * from './a.js'` 이면 밖에서 읽은 값이 모두 `undefined` 였다.
const source =
  'export const x = { k: 5 }; export let n = 1; export const inc = () => { n++; }; export default 9;';
const cases: Record<string, { files: Record<string, string>; read: string; expected: string }> = {
  'nothing else in the file': {
    files: { 'index.js': "export * from './a.js';", 'a.js': source },
    read: 'm.inc(); console.log(m.x.k, m.n, Object.keys(m).sort().join());',
    expected: '5 2 inc,n,x',
  },
  'two files and an export of its own': {
    files: {
      'index.js':
        "export * from './a.js'; export * from './b.js'; export const own = 1; export { x as y } from './a.js';",
      'a.js': source,
      'b.js': 'export const b = 2;',
    },
    read: 'm.inc(); console.log(m.x.k, m.n, m.own, m.b, m.y === m.x);',
    expected: '5 2 1 2 true',
  },
  'through several files': {
    files: {
      'index.js': "export * from './b/index.js'; export * from './c.js';",
      'b/index.js': "export * from '../a.js'; export const b = 2;",
      'c.js': "export * from './a.js'; export const c = 3;",
      'a.js': source,
    },
    read: 'm.inc(); console.log(m.x.k, m.n, m.b, m.c);',
    expected: '5 2 2 3',
  },
  'a name of its own hides the other one': {
    files: {
      'index.js': "export * from './a.js'; export const n = 'own'; export default 'mine';",
      'a.js': source,
    },
    read: 'm.inc(); console.log(m.x.k, m.n, m.default);',
    expected: '5 own mine',
  },
  'a private variable of the same name': {
    files: {
      'index.js': "const x = 'private'; export * from './a.js'; export const show = () => x;",
      'a.js': source,
    },
    read: 'console.log(m.x.k, m.show());',
    expected: '5 private',
  },
  // 어느 쪽인지 정할 수 없는 이름은 export 되지 않는다. 같은 값에 두 길로 닿는 것은 괜찮다.
  'two files with the same name': {
    files: {
      'index.js': "export * from './a.js'; export * from './b.js'; export * from './again.js';",
      'a.js': `${source} export const both = 'a';`,
      'b.js': "export const both = 'b'; export const b = 2;",
      'again.js': "export { x } from './a.js';",
    },
    read: "console.log('both' in m, m.x.k, m.b);",
    expected: 'false 5 2',
  },
  'files that import each other': {
    files: {
      'index.js': "export * from './b.js'; export const own = 1;",
      'b.js':
        "export * from './index.js'; export * from './a.js'; import * as whole from './index.js'; export const b = () => whole.own + whole.x.k;",
      'a.js': source,
    },
    read: 'm.inc(); console.log(m.x.k, m.n, m.own, m.b());',
    expected: '5 2 1 6',
  },
  'the file uses the names as well': {
    files: {
      'index.js':
        "import { x, inc } from './b.js'; import * as whole from './b.js'; export * from './b.js'; inc(); export { whole }; export const own = x.k;",
      'b.js': "export * from './a.js';",
      'a.js': source,
    },
    read: 'console.log(m.x.k, m.n, m.own, m.whole.x.k, m.whole.n);',
    expected: '5 2 5 5 2',
  },
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('export * in preserved files', () => {
  for (const [name, { files, read, expected }] of Object.entries(cases)) {
    for (const format of ['cjs', 'esm']) {
      for (const args of [[], ['--minify'], ['--target=es5']]) {
        test(`${name}: ${format} ${args.join()}`, async () => {
          const fixture = await createFixture(files);
          cleanup = fixture.cleanup;
          const out = join(fixture.dir, 'out');
          const built = await runZntc([
            '--bundle',
            join(fixture.dir, 'index.js'),
            '--preserve-modules',
            `--preserve-modules-root=${fixture.dir}`,
            `--format=${format}`,
            '--platform=node',
            '--outdir',
            out,
            ...args,
          ]);
          expect(built.exitCode, built.stderr).toBe(0);
          const type = format === 'esm' ? 'module' : 'commonjs';
          writeFileSync(join(out, 'package.json'), JSON.stringify({ type }));
          const run = async (file: string, code: string) => {
            writeFileSync(join(out, file), code);
            return (await runNode(join(out, file))).stdout;
          };
          expect(await run('user.mjs', "import { x } from './index.js'; console.log(x.k);")).toBe(
            '5',
          );
          const load = {
            cjs: "const m = require('./index.js');",
            esm: "import * as m from './index.js';",
          }[format];
          expect(await run(`reader.${format === 'esm' ? 'mjs' : 'cjs'}`, `${load} ${read}`)).toBe(
            expected,
          );
        });
      }
    }
  }
});
