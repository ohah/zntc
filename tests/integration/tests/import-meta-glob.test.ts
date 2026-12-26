import { afterEach, describe, expect, test } from 'bun:test';
import { readFile, readdir, symlink, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import {
  OUTPUT_LAYOUTS,
  buildAndRunEntries,
  createFixture,
  createNdjsonTail,
  killAndWait,
  runNode,
  runZntc,
  spawnWatchJson,
  waitForNdjsonLines,
} from './helpers';

// `import.meta.glob` 은 호출을 `import("./m/a.js")` 글자로 바꾸기만 했다. 그 파일들은 그래프의 모듈이
// 아니어서 번들 어디에도 없었고, 같은 패턴을 두 번 쓰면 뒤의 호출이 앞의 옵션을 따랐다.
const MODULES = {
  'm/a.js': "export default 'A'; export const n = 'an';",
  'm/b.js': "export default 'B'; export const n = 'bn';",
  'm/sub/c.js': "export default 'C'; export const n = 'cn';",
};
const LOAD =
  'const load = async (o) => console.log(JSON.stringify(Object.fromEntries(await Promise.all(Object.entries(o).map(async ([k, v]) => [k, await v()])))));';

const cases: Record<
  string,
  { files: Record<string, string>; entries?: string[]; expected: string[] }
> = {
  lazy: {
    files: {
      'main.js': `${LOAD} const o = import.meta.glob('./m/*.js'); load({ a: async () => (await o['./m/a.js']()).default, b: async () => (await o['./m/b.js']()).n });`,
    },
    expected: ['{"a":"A","b":"bn"}'],
  },
  'lazy with import': {
    files: { 'main.js': `${LOAD} load(import.meta.glob('./m/*.js', { import: 'n' }));` },
    expected: ['{"./m/a.js":"an","./m/b.js":"bn"}'],
  },
  'lazy with import default': {
    files: { 'main.js': `${LOAD} load(import.meta.glob('./m/*.js', { import: 'default' }));` },
    expected: ['{"./m/a.js":"A","./m/b.js":"B"}'],
  },
  eager: {
    files: {
      'main.js':
        "const o = import.meta.glob('./m/*.js', { eager: true }); for (const k in o) console.log(k, o[k].default, o[k].n);",
    },
    expected: ['./m/a.js A an\n./m/b.js B bn'],
  },
  'eager with import, twice in one statement': {
    files: {
      'main.js':
        "console.log(JSON.stringify([import.meta.glob('./m/*.js', { eager: true, import: 'n' }), import.meta.glob('./m/*.js', { eager: true, import: 'default' })]));",
    },
    expected: ['[{"./m/a.js":"an","./m/b.js":"bn"},{"./m/a.js":"A","./m/b.js":"B"}]'],
  },
  'one pattern with different options': {
    files: {
      'main.js':
        "const l = import.meta.glob('./m/*.js'); const e = import.meta.glob('./m/*.js', { eager: true, import: 'default' }); console.log(typeof l['./m/a.js'], e['./m/a.js']); l['./m/b.js']().then((x) => console.log(x.n, e['./m/b.js']));",
    },
    expected: ['function A\nbn B'],
  },
  'lists, exclusions and braces': {
    files: {
      'main.js':
        "const keys = (o) => console.log(Object.keys(o).join()); keys(import.meta.glob(['./m/**/*.js', '!./m/b.js'])); keys(import.meta.glob(['./m/**/*.js', '!**/c.js'])); keys(import.meta.glob(['./m/{a,b}.js', './m/a.js', './m/su?/*.js']));",
    },
    expected: ['./m/a.js,./m/sub/c.js\n./m/a.js,./m/b.js\n./m/a.js,./m/b.js,./m/sub/c.js'],
  },
  query: {
    files: {
      't/a.txt': 'hello',
      't/b.txt': "it's",
      'main.js':
        "console.log(JSON.stringify([import.meta.glob('./t/*.txt', { query: '?raw', eager: true, import: 'default' }), import.meta.glob('./t/a.txt', { query: 'raw', eager: true, import: 'default' })])); import.meta.glob('./t/*.txt', { query: '?raw' })['./t/b.txt']().then((x) => console.log(x.default));",
    },
    expected: ['[{"./t/a.txt":"hello","./t/b.txt":"it\'s"},{"./t/a.txt":"hello"}]\nit\'s'],
  },
  JSON: {
    files: {
      'd/x.json': '{"k":1}',
      'd/y.json': '[2]',
      'main.js':
        "console.log(JSON.stringify([import.meta.glob('./d/*.json', { eager: true, import: 'default' }), import.meta.glob('./d/x.json', { eager: true, import: 'k' })])); import.meta.glob('./d/*.json')['./d/y.json']().then((x) => console.log(x.default[0]));",
    },
    expected: ['[{"./d/x.json":{"k":1},"./d/y.json":[2]},{"./d/x.json":1}]\n2'],
  },
  'CommonJS files': {
    files: {
      'c/a.cjs': 'exports.v = 4;',
      'main.js':
        "const e = import.meta.glob('./c/*.cjs', { eager: true }); import.meta.glob('./c/*.cjs')['./c/a.cjs']().then((x) => console.log(e['./c/a.cjs'].v, x.v));",
    },
    expected: ['4 4'],
  },
  'files with top-level await': {
    files: {
      't/a.js': 'export const v = await Promise.resolve(4);',
      'main.js':
        "const e = import.meta.glob('./t/*.js', { eager: true, import: 'v' }); import.meta.glob('./t/*.js')['./t/a.js']().then((x) => console.log(e['./t/a.js'], x.v));",
    },
    expected: ['4 4'],
  },
  TypeScript: {
    entries: ['main.ts'],
    files: {
      't/a.ts': 'export interface X { a: 1 }\nexport const v: number = 4;',
      'main.ts':
        "const e = import.meta.glob<{ v: number }>('./t/*.ts', { eager: true } as const);\nconst l: Record<string, () => Promise<any>> = import.meta.glob('./t/*.ts');\nl['./t/a.ts']!().then((x) => console.log(e['./t/a.ts']!.v, x.v));",
    },
    expected: ['4 4'],
  },
  'no match': {
    files: { 'main.js': "console.log(JSON.stringify(import.meta.glob('./none/*.js')));" },
    expected: ['{}'],
  },
  'without itself, hidden files and node_modules': {
    files: {
      'x.js': '',
      '.h.js': '',
      'node_modules/p/i.js': '',
      'main.js':
        "console.log(Object.keys(import.meta.glob('./*.js')).join(), Object.keys(import.meta.glob('./**/*.js')).filter((k) => !/^.\\/(m|out-\\w+)\\//.test(k)).join(), Object.keys(import.meta.glob('./.*.js')).join());",
    },
    expected: ['./x.js ./x.js ./.h.js'],
  },
  'eager files run before the imports of the file': {
    files: {
      'o/a.js': "console.log('a');",
      'first.js': "console.log('first');",
      'main.js':
        "'use strict'; import './first.js'; import.meta.glob('./o/*.js', { eager: true }); console.log('main');",
    },
    expected: ['a\nfirst\nmain'],
  },
  'names of the file stay its own': {
    files: {
      'main.js':
        "const __glob0 = 7, m = 8; const o = import.meta.glob('./m/*.js', { eager: true, import: 'default' }); console.log(__glob0, m, o['./m/a.js']);",
    },
    expected: ['7 8 A'],
  },
  'shared by two entries': {
    entries: ['main.js', 'other.js'],
    files: {
      'main.js':
        "import.meta.glob('./m/*.js')['./m/a.js']().then((x) => console.log('main', x.default));",
      'other.js':
        "const o = import.meta.glob('./m/*.js', { eager: true }); console.log('other', o['./m/a.js'].default);",
    },
    expected: ['main A', 'other A'],
  },
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('import.meta.glob brings its files into the output', () => {
  for (const [name, { files, entries = ['main.js'], expected }] of Object.entries(cases)) {
    for (const [layout, format] of OUTPUT_LAYOUTS) {
      if (layout === 'single' && entries.length > 1) continue;
      test(`${name}: ${layout} ${format}`, async () => {
        const fixture = await createFixture({ ...MODULES, ...files });
        cleanup = fixture.cleanup;
        for (const args of [[], ['--minify']]) {
          expect(
            await buildAndRunEntries(fixture.dir, entries, [layout, format], args),
            args.join(),
          ).toEqual(expected);
        }
      });
    }
  }

  test('makes one chunk of each lazy file', async () => {
    const fixture = await createFixture({
      ...MODULES,
      'main.js': "globalThis.pages = import.meta.glob('./m/*.js');",
    });
    cleanup = fixture.cleanup;
    const out = join(fixture.dir, 'out');
    const built = await runZntc([
      '--bundle',
      join(fixture.dir, 'main.js'),
      '--splitting',
      '--outdir',
      out,
    ]);
    expect(built.exitCode, built.stderr).toBe(0);
    const names = (await readdir(out)).map((name) => name.replace(/-[0-9a-f]{8}/, '')).sort();
    expect(names).toEqual(['a.js', 'b.js', 'main.js']);
  });

  test('looks from the project root for a leading slash', async () => {
    const fixture = await createFixture({
      'package.json': '{}',
      'lib/x.js': 'export default 1;',
      'src/main.js':
        "console.log(Object.keys(import.meta.glob('../lib/*.js')).join(), JSON.stringify(import.meta.glob('/lib/*.js', { eager: true, import: 'default' })));",
    });
    cleanup = fixture.cleanup;
    const out = join(fixture.dir, 'out.mjs');
    const built = await runZntc(['--bundle', join(fixture.dir, 'src/main.js'), '-o', out]);
    expect(built.exitCode, built.stderr).toBe(0);
    const run = Bun.spawnSync(['node', out]);
    expect(run.stdout.toString().trim()).toBe('../lib/x.js {"/lib/x.js":1}');
  });

  test('ends in a folder that links to itself', async () => {
    const fixture = await createFixture({
      'm/a.js': 'export default 1;',
      'main.js': "console.log(Object.keys(import.meta.glob('./m/**/*.js')).join());",
    });
    cleanup = fixture.cleanup;
    await symlink(join(fixture.dir, 'm'), join(fixture.dir, 'm/loop'));
    expect(await buildAndRunEntries(fixture.dir, ['main.js'], ['single', 'esm'])).toEqual([
      './m/a.js,./m/loop/a.js',
    ]);
  });

  test('leaves the text of other positions in the source map alone', async () => {
    const fixture = await createFixture({
      ...MODULES,
      'main.js':
        "const o = import.meta.glob('./m/*.js', { eager: true });\nconsole.log(o);\nthrow new Error('here');\n",
    });
    cleanup = fixture.cleanup;
    const out = join(fixture.dir, 'out.mjs');
    const built = await runZntc([
      '--bundle',
      join(fixture.dir, 'main.js'),
      '-o',
      out,
      '--sourcemap',
    ]);
    expect(built.exitCode, built.stderr).toBe(0);
    const map = JSON.parse(await readFile(`${out}.map`, 'utf8'));
    expect(
      map.sourcesContent.some((text: string) => text?.startsWith('const o = import.meta.glob')),
    ).toBe(true);
    const run = Bun.spawnSync(['node', '--enable-source-maps', out]);
    expect(run.stderr.toString()).toContain('main.js:3:');
  });

  test('builds again when a file appears in the folder, and only then', async () => {
    const fixture = await createFixture({
      'm/a.js': 'export default 1;',
      'main.js': "console.log(Object.keys(import.meta.glob('./m/*.js')).join());",
    });
    // The output goes to the same folder: writing it must not start the next build.
    const out = join(fixture.dir, 'm/out.mjs');
    const events = join(fixture.dir, 'events.ndjson');
    const args = ['--bundle', join(fixture.dir, 'main.js'), '-o', out, '--watch-json'];
    const watcher = spawnWatchJson(args, events);
    cleanup = async () => {
      await killAndWait(watcher);
      await fixture.cleanup();
    };
    const tail = createNdjsonTail();
    await waitForNdjsonLines(events, 1, tail);
    expect((await runNode(out)).stdout).toBe('./m/a.js');
    await Bun.sleep(500);
    await writeFile(join(fixture.dir, 'm/b.js'), 'export default 2;');
    const deadline = Date.now() + 20000;
    while (!(await readFile(out, 'utf8')).includes('./m/b.js') && Date.now() < deadline)
      await Bun.sleep(50);
    expect((await runNode(out)).stdout).toBe('./m/a.js,./m/b.js');
    await Bun.sleep(700);
    expect((await readFile(events, 'utf8')).trim().split('\n').length).toBeLessThanOrEqual(4);
  });

  const invalid: [string, string][] = [
    ["import.meta.glob('m/*.js')", "must start with './', '../' or '/'"],
    ['import.meta.glob(pattern)', 'must be string literals'],
    ["import.meta.glob(['./m/*.js', pattern])", 'must be string literals'],
    ["import.meta.glob('./m/[ab].js')", 'only support *, **, ? and {a,b}'],
    ["import.meta.glob('./m/*.js', options)", 'must be an object literal'],
    ["import.meta.glob('./m/*.js', { eager })", 'must be written out'],
    ["import.meta.glob('./m/*.js', { eager: eager })", "'eager' must be true or false"],
    [
      "import.meta.glob('./m/*.js', { as: 'raw' })",
      "only has the options 'eager', 'import' and 'query'",
    ],
    ['import.meta.glob()', 'takes patterns'],
  ];
  for (const [call, message] of invalid) {
    test(`rejects ${call}`, async () => {
      const fixture = await createFixture({
        ...MODULES,
        'main.js': `const pattern = './m/*.js', options = {}, eager = true;\nconsole.log(pattern, options, eager, ${call});\n`,
      });
      cleanup = fixture.cleanup;
      const built = await runZntc([
        '--bundle',
        join(fixture.dir, 'main.js'),
        '-o',
        join(fixture.dir, 'out.js'),
      ]);
      expect(built.exitCode).toBe(1);
      expect(built.stderr).toContain('ZNTC0206');
      expect(built.stderr).toContain('main.js:2:');
      expect(built.stderr).toContain(message);
    });
  }
});
