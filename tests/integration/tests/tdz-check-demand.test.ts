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
