import { afterEach, describe, expect, test } from 'bun:test';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// CommonJS 출력은 외부 패키지를 이름 있는 `import` 로만 불렀다. `import 'pkg'` 와 `export * from 'pkg'` 는
// 사라졌고, `export { p } from 'pkg'` 는 선언이 없는 변수를 읽었다. CommonJS 파일의 `export *` 도 그
// 파일을 실행하지 않았다.
const pkg =
  "console.log('pkg'); exports.p = 1; exports.count = 0; exports.bump = () => { exports.count++; }; exports.default = 'not passed on';";
const common = "console.log('common'); exports.q = { k: 2 }; exports.own = 'hidden';";
const cases: Record<string, { files: Record<string, string>; read: string; expected: string }> = {
  'import without names': {
    files: { 'index.js': "import 'pkg'; console.log('index'); export const own = 1;" },
    read: 'console.log(m.own);',
    expected: 'pkg\nindex\n1',
  },
  'names of a package': {
    files: {
      'index.js':
        "const p = 'private'; export { p as q, default as whole } from 'pkg'; export { count } from 'pkg'; export * as ns from 'pkg'; console.log('index'); export const own = p;",
    },
    read: 'm.ns.bump(); console.log(m.q, m.count, m.whole.p, m.ns.default === m.whole, m.own);',
    expected: 'pkg\nindex\n1 1 1 true private',
  },
  'the default of a package alone': {
    files: { 'index.js': "export { default } from 'pkg';" },
    read: 'console.log((m.default.p ? m.default : m).p);',
    expected: 'pkg\n1',
  },
  'everything of a package': {
    files: { 'index.js': "export * from 'pkg'; console.log('index'); export const own = 1;" },
    read: "m.bump(); console.log(m.p, m.count, m.own, 'default' in m);",
    expected: 'pkg\nindex\n1 1 1 false',
  },
  'everything of a package next to a default': {
    files: { 'index.js': "export * from 'pkg'; export default 'mine';" },
    read: 'console.log(m.p, m.default);',
    expected: 'pkg\n1 mine',
  },
  'everything of a CommonJS file': {
    files: {
      'index.js': "export * from './common.cjs'; console.log('index'); export const own = 1;",
      'common.cjs': common,
    },
    read: 'console.log(m.q.k, m.own);',
    expected: 'common\nindex\n2 1',
  },
  'through another file': {
    files: {
      'index.js': "export * from './middle.js'; console.log('index');",
      'middle.js':
        "export * from 'pkg'; export * from './common.cjs'; console.log('middle'); export const own = 1;",
      'common.cjs': common,
    },
    read: 'm.bump(); console.log(m.p, m.count, m.q.k, m.own);',
    expected: 'pkg\ncommon\nmiddle\nindex\n1 1 2 1',
  },
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

const layouts: Record<string, string[]> = {
  single: ['-o', 'out/index.js'],
  splitting: ['--splitting', '--outdir', 'out'],
  'preserve-modules': ['--preserve-modules', '--outdir', 'out'],
};
describe('CommonJS output passes on what other modules export', () => {
  for (const [name, { files, read, expected }] of Object.entries(cases)) {
    for (const [layout, output] of Object.entries(layouts)) {
      test(`${name}: ${layout}`, async () => {
        const fixture = await createFixture({
          ...files,
          'node_modules/pkg/package.json': '{"name":"pkg","main":"index.js"}',
          'node_modules/pkg/index.js': pkg,
        });
        cleanup = fixture.cleanup;
        for (const args of [[], ['--minify'], ['--target=es5']]) {
          const built = await runZntc([
            '--bundle',
            join(fixture.dir, 'index.js'),
            '--format=cjs',
            '--platform=node',
            '--external:pkg',
            ...output.map((arg) => (arg.startsWith('out') ? join(fixture.dir, arg) : arg)),
            ...args,
          ]);
          expect(built.exitCode, built.stderr).toBe(0);
          const user = join(fixture.dir, 'out', 'user.cjs');
          writeFileSync(user, `const m = require('./index.js'); ${read}`);
          expect((await runNode(user)).stdout, args.join()).toBe(expected);
        }
      });
    }
  }

  // Node 는 `import` 할 때 CommonJS 파일을 실행하지 않고 이름을 찾는다.
  test('import finds the names of a package', async () => {
    const fixture = await createFixture({
      'index.js': "export * from 'pkg'; export { p as again } from 'pkg';",
      'node_modules/pkg/package.json': '{"name":"pkg","main":"index.js"}',
      'node_modules/pkg/index.js': pkg,
      'user.mjs': "import { p, again } from './out/index.js'; console.log(p, again);",
    });
    cleanup = fixture.cleanup;
    for (const output of Object.values(layouts)) {
      const built = await runZntc([
        '--bundle',
        join(fixture.dir, 'index.js'),
        '--format=cjs',
        '--platform=node',
        '--external:pkg',
        ...output.map((arg) => (arg.startsWith('out') ? join(fixture.dir, arg) : arg)),
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      expect((await runNode(join(fixture.dir, 'user.mjs'))).stdout).toBe('pkg\n1 1');
    }
  });
});
