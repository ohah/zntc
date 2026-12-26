import { afterAll, describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

/** [name, module source, whether a read can come before the initialization] */
const CASES: Array<[string, string, boolean]> = [
  [
    'an arrow function after the declaration',
    'function f() { const x = 1; const g = () => x + 1; return g(); } out(f());',
    false,
  ],
  [
    'a method and a class after the declaration',
    'function f() { let x = 1; class C { #p = x; static s = x; get() { return x + this.#p; } } const o = { m() { return x; } }; x = 5; return [new C().get(), C.s, o.m()]; } out(f());',
    false,
  ],
  [
    'an arrow function before the declaration, called after it',
    'function f() { const g = () => x; const x = 3; return g(); } out(f());',
    true,
  ],
  [
    'an arrow function before the declaration, called too early',
    'function f() { const g = () => x; g(); const x = 3; return x; } out(f());',
    true,
  ],
  [
    'an arrow function in its own initializer',
    'function f() { const x = [1].map(() => typeof x); return x; } out(f());',
    true,
  ],
  [
    'a function declaration that is only used after the declaration',
    'function f() { const x = 2; return g(); function g() { return twice() + x; } function twice() { return x * 10; } } out(f());',
    false,
  ],
  [
    'a function declaration that is called too early',
    'function f() { g(); const x = 2; return x; function g() { return x; } } out(f());',
    true,
  ],
  [
    'a function declaration that is called too early by another one',
    'function f() { k(); const x = 2; return x; function g() { return x; } function k() { return [1].map(() => g()); } } out(f());',
    true,
  ],
  [
    'a function declaration that is handed out too early',
    'function f(list) { const o = { g }; list.push(...[1].map(o.g)); const x = 2; return x; function g() { return x; } } out(f([]));',
    true,
  ],
  [
    'a function declaration in a block',
    'function f() { { const x = 4; inner(); function inner() { out(x); } } return 0; } out(f());',
    false,
  ],
  [
    'a component that is rendered too early',
    'const h = (type) => type(); function f() { const el = <View />; const x = 2; return el + x; function View() { return x; } } out(f());',
    true,
  ],
  [
    'a JSX factory that is called too early',
    'out(<a />); const x = 2; function h() { return x; }',
    true,
  ],
  [
    'a JSX fragment that is rendered too early',
    'const h = (type) => type(); out(<></>); const x = 2; function Part() { return x; }',
    true,
  ],
  ['an exported function', 'export function f() { return x; } const x = 1; out(f());', true],
  [
    'a function that is exported by a list',
    'function f() { return x; } const x = 1; out(f()); export { f as other };',
    true,
  ],
  ['a private function of the module', 'const x = 1; out(f()); function f() { return x; }', false],
  [
    'a later case of a switch',
    'function f(k) { switch (k) { case 0: let x = 1; return x; case 1: return [1].map(() => x); } } out(f(0)); out(f(1));',
    true,
  ],
  [
    'a closure of an earlier round of a loop',
    'function f() { const all = []; let g = null; for (const i of [1, 2, 3]) { if (g) all.push(g()); const x = i * 2; g = () => x; } return all; } out(f());',
    false,
  ],
  [
    'an assignment to a constant in a closure',
    'function f() { const x = 1; const g = () => { x = 2; }; g(); return x; } out(f());',
    true,
  ],
];

const PRELUDE = `globalThis.log = []; globalThis.out = (value) => log.push(JSON.stringify(value));
process.on('uncaughtException', (error) => log.push(error.constructor.name));
process.on('exit', () => console.log(log.join('|')));`;

describe('a read is only checked when it can come before the initialization', () => {
  const cleanups: Array<() => Promise<void>> = [];
  afterAll(() => Promise.all(cleanups.map((cleanup) => cleanup())));

  test.each(CASES)('%s', async (_name, source, early) => {
    const fixture = await createFixture({
      'prelude.cjs': PRELUDE,
      'module.jsx': source.includes('export') ? source : `${source} export {};`,
      'entry.js': "import './module.jsx';",
    });
    cleanups.push(fixture.cleanup);
    const build = async (output: string, ...args: string[]) => {
      const result = await runZntcInDir(fixture.dir, [
        ...args,
        '--platform=node',
        '--format=esm',
        '--jsx=classic',
        '--jsx-factory=h',
        '--jsx-fragment=Part',
        '-o',
        output,
      ]);
      expect(result.exitCode, result.stderr).toBe(0);
      const child = spawnSync('node', ['-r', './prelude.cjs', output], {
        cwd: fixture.dir,
        encoding: 'utf8',
      });
      expect(child.stderr).toBe('');
      return child.stdout;
    };

    const expected = await build('native.mjs', 'module.jsx', '--target=esnext');
    expect(await build('file.mjs', 'module.jsx', '--target=es5')).toBe(expected);
    expect(
      await build('bundle.mjs', '--bundle', 'entry.js', '--target=es5', '--minify-syntax'),
    ).toBe(expected);
    const bundle = await Bun.file(join(fixture.dir, 'bundle.mjs')).text();
    expect(/\b__tdz\("/.test(bundle)).toBe(early);
  });
});

test('the other reads and writes of such a variable are not checked', async () => {
  const fixture = await createFixture({
    'package.json': '{"type":"module"}',
    'entry.js': `const early = () => total; try { early(); } catch (error) { console.log(error.name); }
      let total = 1; total += 2; total++; const late = () => (total = total * 2); [total] = [total + 1];
      function last() { return total ??= 7; } console.log(total, late(), early(), last());`,
  });
  try {
    const native = spawnSync('node', ['entry.js'], { cwd: fixture.dir, encoding: 'utf8' });
    const args = ['--bundle', 'entry.js', '--format=iife', '--target=es5', '-o', 'out.cjs'];
    const built = await runZntcInDir(fixture.dir, args);
    expect(built.exitCode, built.stderr).toBe(0);
    const child = spawnSync('node', ['out.cjs'], { cwd: fixture.dir, encoding: 'utf8' });
    expect(child.stderr + child.stdout).toBe(native.stdout);
    const code = await Bun.file(join(fixture.dir, 'out.cjs')).text();
    expect(code.match(/__tdz\("total"/g)).toHaveLength(1);
  } finally {
    await fixture.cleanup();
  }
});

// An export that is not initialized yet reads as undefined in React Native bundles.
test('only an export with a check of its own needs a flag', async () => {
  const fixture = await createFixture({
    'a.js': `
      import { seen } from './b.js';
      const before = seen;
      export const plain = 'plain';
      export function early() { return checked; }
      export const checked = 'checked';
      export class Named {}
      export default (() => 'default')();
      export const all = () => [...before, plain, checked, typeof Named];
    `,
    'b.js': `
      import text, { plain, checked, early, Named } from './a.js';
      export const seen = [() => plain, () => checked, () => Named, () => text, early].map((read) => {
        try { return String(read()); } catch (error) { return error.name; }
      });
    `,
    'entry.js': "import { all } from './a.js'; console.log(all().join());",
  });
  try {
    for (const minify of [[], ['--minify-syntax']]) {
      const built = await runZntcInDir(fixture.dir, [
        '--bundle',
        'entry.js',
        '--platform=react-native',
        ...minify,
        '-o',
        'out.js',
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      const child = spawnSync('node', ['out.js'], { cwd: fixture.dir, encoding: 'utf8' });
      expect(child.stderr + child.stdout).toBe(
        'undefined,undefined,undefined,undefined,ReferenceError,plain,checked,function\n',
      );
      const code = await Bun.file(join(fixture.dir, 'out.js')).text();
      expect(new Set(code.match(/\b__initialized\w*(\$\d+)?/g)).size).toBe(1);
    }
  } finally {
    await fixture.cleanup();
  }
});

// The flag was read before the module was started, so each of these was undefined.
test.each([
  ['cjs', []],
  ['esm', []],
  ['cjs', ['--minify']],
  ['esm', ['--minify']],
])('preserved modules for React Native read through a barrel: %s %p', async (format, more) => {
  const fixture = await createFixture({
    'package.json': '{"type":"module"}',
    'local.js':
      "export const other = 'local'; export class Kind { static k = 'K'; } export default () => 'made';",
    'star.js': "export * from './local.js';",
    'named.js': "export { other, Kind, default as made } from './local.js';",
    'two.js': "export * from './star.js'; export { made } from './named.js';",
    'a.js': "import { other } from './star.js'; console.log(other);",
    'b.js': "import { made } from './named.js'; console.log(made());",
    'c.js': "import { Kind } from './two.js'; console.log(Kind.k);",
    'd.js': "import { made } from './two.js'; console.log(made());",
  });
  try {
    for (const [entry, value] of [
      ['a.js', 'local'],
      ['b.js', 'made'],
      ['c.js', 'K'],
      ['d.js', 'made'],
    ]) {
      const args = ['--bundle', entry, '--platform=react-native', `--format=${format}`];
      args.push('--preserve-modules', '--outdir', 'out', ...more);
      const built = await runZntcInDir(fixture.dir, args);
      expect(built.exitCode, built.stderr).toBe(0);
      const type = format === 'esm' ? 'module' : 'commonjs';
      await Bun.write(join(fixture.dir, 'out/package.json'), `{"type":"${type}"}`);
      const child = spawnSync('node', [`out/${entry}`], { cwd: fixture.dir, encoding: 'utf8' });
      expect(child.stderr + child.stdout).toBe(`${value}\n`);
    }
  } finally {
    await fixture.cleanup();
  }
});
