import { afterEach, describe, expect, test } from 'bun:test';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runNode, runZntcInDir } from './helpers';

// CommonJS 파일이 엔트리이면 출력의 값도 그 파일의 `module.exports` 다. ES 모듈 출력과 나뉜 CommonJS 출력에는 아무것도
// 없었고, 그 엔트리를 가져오는 다른 엔트리는 `require_lib is not defined` 로 끝났다.
const files = {
  'lib.cjs': "exports.name = 'lib'; exports.list = [1]; exports.self = () => exports.name;",
  'fn.cjs': "module.exports = () => 'called'; module.exports.more = 1;",
  'loud.cjs': "console.log('loud');",
  'data.json': '{"k":5}',
  'marked.cjs':
    "Object.defineProperty(exports, '__esModule', { value: true }); exports.default = 'inner'; exports.named = 2;",
  // 서로를 부르는 두 엔트리.
  'left.cjs':
    "exports.left = 'l'; const right = require('./right.cjs'); exports.both = () => exports.left + right.right;",
  'right.cjs':
    "exports.right = 'r'; const left = require('./left.cjs'); exports.both = () => left.left + exports.right;",
};
const layouts: [string, string[]][] = [
  ['one file', []],
  ['splitting', ['--splitting']],
  ['preserve-modules', ['--preserve-modules']],
];

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

/** 만든 파일들을 `import()` 와 `require()` 로 읽는 프로그램의 출력. */
async function run(dir: string, format: string, args: string[], entries: string[], code: string) {
  const out = `out-${format}${args.join('')}`;
  const built = await runZntcInDir(dir, [
    '--bundle',
    ...entries,
    `--format=${format}`,
    '--platform=node',
    '--entry-names=[name]',
    '--outdir',
    out,
    ...args,
  ]);
  expect(built.exitCode, built.stderr).toBe(0);
  writeFileSync(
    join(dir, out, 'package.json'),
    JSON.stringify({ type: format === 'esm' ? 'module' : 'commonjs' }),
  );
  writeFileSync(join(dir, out, 'user.mjs'), code);
  return (await runNode(join(dir, out, 'user.mjs'))).stdout;
}

describe('the value of a CommonJS entry', () => {
  for (const [layout, layoutArgs] of layouts) {
    for (const format of ['esm', 'cjs']) {
      for (const [entry, read, expected] of [
        ['lib.cjs', 'm.name, m.list, m.self()', 'lib [ 1 ] lib'],
        ['fn.cjs', 'm(), m.more', 'called 1'],
        ['data.json', 'm.k', '5'],
        ['marked.cjs', 'm.default, m.named', 'inner 2'],
      ]) {
        test(`${entry}: ${layout}, ${format}`, async () => {
          const fixture = await createFixture(files);
          cleanup = fixture.cleanup;
          const name = layout === 'one file' ? 'bundle' : entry!.replace(/\.\w+$/, '');
          for (const args of [[], ['--minify']]) {
            const file =
              layoutArgs.includes('--preserve-modules') && entry === 'data.json'
                ? 'data.json'
                : name;
            const code = `import { default as m } from './${file}.js'; console.log(${read});`;
            expect(
              await run(fixture.dir, format, [...layoutArgs, ...args], [entry!], code),
              args.join(),
            ).toBe(expected!);
          }
        });
      }
    }
  }
});

describe('a CommonJS file that has a chunk of its own', () => {
  const programs: Record<string, [string, string]> = {
    'default and names': [
      "import d, { name } from './lib.cjs'; console.log(d.name, name);",
      'lib lib',
    ],
    'as a value': [
      "import * as all from './lib.cjs'; const list = [all]; console.log(list[0].name, list[0].default.name);",
      'lib lib',
    ],
    'as a namespace': [
      "import * as all from './lib.cjs'; console.log(all.name, Object.keys(all).includes('list'));",
      'lib true',
    ],
    'with a marker': ["import d, { named } from './marked.cjs'; console.log(d, named);", 'inner 2'],
    'a function': ["import call from './fn.cjs'; console.log(call(), call.more);", 'called 1'],
    'export from': [
      "export { name } from './lib.cjs'; import { name } from './lib.cjs'; console.log(name);",
      'lib',
    ],
    'through another file': ["import { name } from './pass.js'; console.log(name);", 'lib'],
    'through export *': ["import { name } from './star.js'; console.log(name);", 'lib'],
    'require()': ["const lib = require('./lib.cjs'); console.log(lib.name);", 'lib'],
    data: ["import data, { k } from './data.json'; console.log(data.k, k);", '5 5'],
  };
  const others = ['lib.cjs', 'marked.cjs', 'fn.cjs', 'data.json'];
  for (const [name, [code, expected]] of Object.entries(programs)) {
    for (const [how, entries, opened] of [
      ['another entry', others, ''],
      ['import()', [], others.map((file) => `import('./${file}');`).join(' ')],
    ] as [string, string[], string][]) {
      test(`${name}, ${how}`, async () => {
        const fixture = await createFixture({
          ...files,
          'pass.js': "export { name } from './lib.cjs';",
          'star.js': "export * from './lib.cjs';",
          'main.js': `${code} ${opened}`,
        });
        cleanup = fixture.cleanup;
        for (const format of ['esm', 'cjs']) {
          for (const args of [[], ['--minify'], ['--target=es5']]) {
            const output = await run(
              fixture.dir,
              format,
              ['--splitting', ...args],
              ['main.js', ...entries],
              "import './main.js';",
            );
            expect(output, [format, ...args].join()).toBe(expected);
          }
        }
      });
    }
  }

  test('an entry that is required, but not reached, does not run', async () => {
    const fixture = await createFixture({
      ...files,
      'main.js': "if (globalThis.never) require('./loud.cjs'); console.log('quiet');",
    });
    cleanup = fixture.cleanup;
    const entries = ['main.js', 'loud.cjs'];
    expect(await run(fixture.dir, 'cjs', ['--splitting'], entries, "import './main.js';")).toBe(
      'quiet',
    );
  });

  test('entries that require each other', async () => {
    const fixture = await createFixture(files);
    cleanup = fixture.cleanup;
    const code =
      "import l from './left.js'; import r from './right.js'; console.log(l.both(), r.both());";
    expect(await run(fixture.dir, 'cjs', ['--splitting'], ['left.cjs', 'right.cjs'], code)).toBe(
      'lr lr',
    );
  });
});
