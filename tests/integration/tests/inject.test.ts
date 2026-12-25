/// --inject: the file runs first, and free names are bound to what it exports.
import { afterEach, expect, test } from 'bun:test';
import { existsSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import {
  createFixture,
  createNdjsonTail,
  killAndWait,
  runNode,
  runZntcInDir,
  spawnWatchJson,
  waitForNdjsonLines,
} from './helpers';

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

async function fixture(files: Record<string, string>) {
  const fx = await createFixture(files);
  cleanup = fx.cleanup;
  return {
    dir: fx.dir,
    /** Bundles, runs the result and returns its code and what it printed. */
    async run(entry: string, args: string[], output = 'out.mjs') {
      const build = await runZntcInDir(fx.dir, [
        '--bundle',
        entry,
        ...args,
        ...(args.includes('--outdir') ? [] : ['-o', output]),
      ]);
      expect(build.exitCode, build.stderr).toBe(0);
      const file = join(fx.dir, output);
      return { code: readFileSync(file, 'utf8'), ...(await runNode(file)) };
    },
  };
}

const files = {
  'entry.js': [
    'import { own } from "./own.js";',
    'import common from "./common.cjs";',
    'import "./plain.js";',
    'function shadow(Buf) { return Buf; }',
    'console.log(typeof Buf, Buf, JSON.stringify({ Buf }), typeof missing, shadow(3), own, common);',
    'import("./lazy.js").then((m) => console.log(m.lazy));',
  ].join('\n'),
  'own.js': 'const Buf = "own";\nexport const own = Buf;\n',
  'common.cjs': 'module.exports = [Buf, helper()].join();\n',
  'plain.js': 'console.log("plain", globalThis.ready);\n',
  'lazy.js': 'export const lazy = "lazy " + Buf;\n',
  'shim.js': [
    'globalThis.ready = true;',
    'export const Buf = "BUF";',
    'export const unused = "UNUSED CONST";',
    'export function helper() { return "helper"; }',
    'export { heavy } from "./heavy.js";',
  ].join('\n'),
  'heavy.js': 'export function heavy() { return "UNUSED REEXPORT"; }\n',
};
const stdout = 'plain true\nstring BUF {"Buf":"BUF"} undefined 3 own BUF,helper\nlazy BUF';

for (const [name, args, output] of [
  ['esm', ['--format=esm'], 'out.mjs'],
  ['esm, minified', ['--format=esm', '--minify'], 'out.mjs'],
  ['cjs', ['--format=cjs'], 'out.cjs'],
  ['iife', ['--format=iife'], 'out.cjs'],
  ['es5', ['--format=cjs', '--target=es5'], 'out.cjs'],
  [
    'splitting',
    ['--format=esm', '--splitting', '--outdir', 'out', '--out-extension:.js=.mjs'],
    'out/entry.mjs',
  ],
  [
    'splitting cjs',
    ['--format=cjs', '--splitting', '--outdir', 'out', '--out-extension:.js=.cjs'],
    'out/entry.cjs',
  ],
  [
    'preserve-modules',
    ['--format=esm', '--preserve-modules', '--outdir', 'out', '--out-extension:.js=.mjs'],
    'out/entry.mjs',
  ],
  [
    'preserve-modules cjs',
    ['--format=cjs', '--preserve-modules', '--outdir', 'out', '--out-extension:.js=.cjs'],
    'out/entry.cjs',
  ],
] as const) {
  test(`binds free names, ${name}`, async () => {
    const fx = await fixture(files);
    const result = await fx.run(
      'entry.js',
      ['--inject:./shim.js', '--platform=node', ...args],
      output,
    );
    expect(result.stdout).toBe(stdout);
    const text = output.startsWith('out/')
      ? readdirSync(join(fx.dir, 'out'))
          .map((file) => readFileSync(join(fx.dir, 'out', file), 'utf8'))
          .join('\n')
      : result.code;
    // The file of a preserved module keeps all its exports.
    if (!name.startsWith('preserve-modules')) expect(text).not.toContain('UNUSED');
  });
}

test('chunks and entries share one evaluation of the file', async () => {
  const fx = await fixture({
    'one.js': 'console.log("one", Buf);\nimport("./lazy.js").then((m) => console.log(m.lazy));\n',
    'two.js': 'console.log("two");\nimport("./lazy.js").then((m) => console.log(m.lazy));\n',
    'lazy.js': 'import common from "./common.cjs";\nexport const lazy = common.value + Buf;\n',
    'common.cjs': 'exports.value = "common " + helper();\n',
    'shim.js':
      'import dep from "./dep.cjs";\nexport const Buf = "BUF" + dep.d;\n' +
      'export function helper() { return "helper "; }\nconsole.log("shim");\n',
    'dep.cjs': 'exports.d = "D";\n',
  });
  for (const [format, extension] of [
    ['--format=esm', '.mjs'],
    ['--format=cjs', '.cjs'],
  ]) {
    for (const layout of ['--splitting', '--preserve-modules']) {
      const build = await runZntcInDir(fx.dir, [
        '--bundle',
        'one.js',
        'two.js',
        '--inject:./shim.js',
        '--platform=node',
        format,
        layout,
        '--outdir',
        'out',
        `--out-extension:.js=${extension}`,
      ]);
      expect(build.exitCode, build.stderr).toBe(0);
      const run = async (name: string) =>
        (await runNode(join(fx.dir, 'out', name + extension))).stdout;
      expect(await run('one')).toBe('shim\none BUFD\ncommon helper BUFD');
      expect(await run('two')).toBe('shim\ntwo\ncommon helper BUFD');
    }
  }
});

test('a file without effects that nothing uses is dropped', async () => {
  const fx = await fixture({
    'entry.js': 'const Buf = 1;\nconsole.log(Buf);\n',
    'shim.js': 'export const Buf = "UNUSED";\n',
  });
  const { code, stdout } = await fx.run('entry.js', ['--inject:./shim.js', '--format=esm']);
  expect(stdout).toBe('1');
  expect(code).not.toContain('UNUSED');
});

test('a file with effects runs before all imports, whatever package.json says', async () => {
  const files = {
    'entry.js':
      'import "./dep.cjs";\nimport { a } from "./a.js";\nconsole.log("entry", a, globalThis.order);\n',
    'dep.cjs': 'console.log("dep", globalThis.order);\n',
    'a.js': 'export const a = globalThis.order;\n',
    'one.js': 'globalThis.order = "one";\n',
    'two.js': 'globalThis.order += " two";\n',
  };
  for (const [config, output] of [
    ['{"name":"app"}', 'dep one two\nentry one two one two'],
    ['{"name":"app","sideEffects":false}', 'entry one two one two'],
  ]) {
    const fx = await fixture({ ...files, 'package.json': config });
    for (const args of [['--format=esm'], ['--format=esm', '--minify']]) {
      const injected = ['--inject:./one.js', '--inject:./two.js', ...args];
      expect((await fx.run('entry.js', injected)).stdout).toBe(output);
    }
    await cleanup?.();
  }
});

test('the first file that exports a name provides it, and define comes before both', async () => {
  const fx = await fixture({
    'entry.js': 'console.log(name, DEFINED);\n',
    'one.js': 'export const name = "one";\nexport const DEFINED = "injected";\n',
    'two.js': 'export const name = "two";\n',
  });
  const { stdout } = await fx.run('entry.js', [
    '--inject:./one.js',
    '--inject:./two.js',
    '--define:DEFINED="defined"',
    '--format=esm',
  ]);
  expect(stdout).toBe('one defined');
});

test('the factory of classic JSX can be injected', async () => {
  const fx = await fixture({
    'entry.jsx': 'console.log(<><b id="1">x</b></>);\n',
    'own.jsx': 'const React = { createElement: () => "own" };\nconsole.log(<b />);\n',
    'react.js': 'export * as React from "./runtime.js";\n',
    'runtime.js':
      'export const Fragment = "fragment";\nexport const createElement = (...parts) => JSON.stringify(parts);\n',
  });
  const args = ['--inject:./react.js', '--jsx=classic', '--format=esm'];
  expect((await fx.run('entry.jsx', args)).stdout).toBe(
    JSON.stringify(['fragment', null, JSON.stringify(['b', { id: '1' }, 'x'])]),
  );
  expect((await fx.run('own.jsx', args)).stdout).toBe('own');
});

test('a type of the same name does not import the file', async () => {
  const fx = await fixture({
    'entry.ts': 'const value: Buf | null = null;\nconsole.log(value);\n',
    'shim.js': 'console.log("shim");\nexport const Buf = "UNUSED";\n',
  });
  const { code, stdout } = await fx.run('entry.ts', ['--inject:./shim.js', '--format=esm']);
  expect(stdout).toBe('shim\nnull');
  expect(code).not.toContain('UNUSED');
});

test('sloppy code stays sloppy', async () => {
  const fx = await fixture({
    'entry.js': 'var scope = { x: 1 };\nwith (scope) console.log(x, Buf, 010);\n',
    'shim.js': 'export const Buf = "BUF";\n',
  });
  const { stdout } = await fx.run('entry.js', ['--inject:./shim.js', '--format=cjs'], 'out.cjs');
  expect(stdout).toBe('1 BUF 8');
});

test('an injected name cannot be assigned to', async () => {
  const fx = await fixture({
    'entry.js': 'Buf = 1;\nconsole.log(Buf);\n',
    'shim.js': 'export const Buf = "BUF";\n',
  });
  const build = await runZntcInDir(fx.dir, [
    '--bundle',
    'entry.js',
    '--inject:./shim.js',
    '-o',
    'out.mjs',
  ]);
  expect(build.exitCode).not.toBe(0);
  expect(build.stderr).toContain('entry.js:1:1');
});

test('the source map shows the source as it is on disk', async () => {
  const fx = await fixture(files);
  const args = ['--inject:./shim.js', '--platform=node', '--format=esm', '--sourcemap'];
  await fx.run('entry.js', args);
  const map = JSON.parse(readFileSync(join(fx.dir, 'out.mjs.map'), 'utf8'));
  for (const name of ['entry.js', 'lazy.js'] as const) {
    const index = map.sources.findIndex((source: string) => source.endsWith(name));
    expect(map.sourcesContent[index]).toBe(files[name]);
  }
});

test('--watch follows the names that the file exports', async () => {
  const fx = await fixture({
    'entry.js': 'console.log(typeof first, typeof second);\n',
    'shim.js': 'export const first = 1;\n',
  });
  const out = join(fx.dir, 'out.mjs');
  const events = join(fx.dir, 'events.ndjson');
  const proc = spawnWatchJson(
    ['--bundle', 'entry.js', '--inject:./shim.js', '--format=esm', '-o', out, '--watch-json'],
    events,
    fx.dir,
  );
  try {
    const tail = createNdjsonTail();
    await waitForNdjsonLines(events, 1, tail);
    expect(existsSync(out)).toBe(true);
    expect((await runNode(out)).stdout).toBe('number undefined');
    writeFileSync(join(fx.dir, 'shim.js'), 'export const second = 1;\n');
    await waitForNdjsonLines(events, tail.parsed.length + 1, tail);
    expect((await runNode(out)).stdout).toBe('undefined number');
  } finally {
    await killAndWait(proc);
  }
}, 20000);
