import { describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

/** Bundle for React Native and run `probe` against the module's globals under Node. */
async function run(
  source: string,
  globals: string,
  probe: string,
  extra: Record<string, string> = {},
  defines: string[] = ['--define:__DEV__=true'],
) {
  const fixture = await createFixture({
    'entry.ts': `${source}\n;(globalThis as any).DONE = (async () => (${probe}))();`,
    ...extra,
  });
  try {
    const result = await runZntcInDir(fixture.dir, [
      '--bundle',
      'entry.ts',
      '--platform=react-native',
      '--format=iife',
      ...defines,
      '-o',
      'out.js',
    ]);
    expect(result.stderr).not.toContain('error');
    expect(result.exitCode).toBe(0);
    const code = `globalThis.global = globalThis; globalThis.__DEV__ = true; ${globals}\nrequire(${JSON.stringify(join(fixture.dir, 'out.js'))});\nglobalThis.DONE.then((value) => console.log(JSON.stringify(value)));`;
    const child = spawnSync('node', ['-e', code], { cwd: fixture.dir, encoding: 'utf8' });
    expect(child.stderr).toBe('');
    return JSON.parse(child.stdout);
  } finally {
    await fixture.cleanup();
  }
}

// `if (__DEV__) {}` makes the module lose a statement, which once left the closure's
// reads of names from outside the module without an owner.
describe('worklets keep the names they read from outside', () => {
  test('a function closes over a global it reads', async () => {
    expect(
      await run(
        "function f() { 'worklet'; if (__DEV__) {} return outside + 1; }",
        'globalThis.outside = 41;',
        '[f(), (f as any).__closure]',
      ),
    ).toEqual([42, { __DEV__: true, outside: 41 }]);
  });

  test('a function with parameter defaults keeps the scopes of its body', async () => {
    expect(
      await run(
        `function clamp(v: number, { low, high } = { low: 0, high: 10 }) {
          'worklet';
          for (const [limit, below] of [[low, true], [high, false]] as const) {
            if (below ? v < limit : v > limit) { const result = limit; return () => result + outside; }
          }
          { const v = outside; low += v; }
          return () => v + low;
        }`,
        'globalThis.outside = 100;',
        '[clamp(-5)(), clamp(50)(), clamp(7)(), clamp(3, { low: 2, high: 3 })(), Object.keys((clamp as any).__closure)]',
      ),
    ).toEqual([100, 110, 107, 105, ['outside']]);
  });

  test('a constructed global brings its class factory', async () => {
    expect(
      await run(
        "function k() { 'worklet'; if (__DEV__) {} return new Outer(3).x; }",
        "globalThis.Outer = class { constructor(x) { this.x = x; } }; Outer.Outer__classFactory = 'F';",
        '[k(), Object.keys((k as any).__closure).sort(), (k as any).__closure.Outer__classFactory]',
      ),
    ).toEqual([3, ['Outer', 'Outer__classFactory', '__DEV__'], 'F']);
  });

  // A getter with the directive becomes a property that holds the worklet.
  test('object methods and getters', async () => {
    expect(
      await run(
        "const o = { m() { 'worklet'; if (__DEV__) {} return one; }, get z() { 'worklet'; return two; } };",
        'globalThis.one = 1; globalThis.two = 2;',
        '[o.m(), (o.m as any).__closure, (o.z as any)(), (o.z as any).__closure]',
      ),
    ).toEqual([1, { __DEV__: true, one: 1 }, 2, { two: 2 }]);
  });

  test('nested worklets', async () => {
    expect(
      await run(
        "const local = 5; const nest = () => { 'worklet'; if (__DEV__) {} const inner = () => { 'worklet'; return outside + local; }; return inner; };",
        'globalThis.outside = 5;',
        '[nest()(), (nest as any).__closure, (nest() as any).__closure]',
      ),
    ).toEqual([10, { __DEV__: true, local: 5, outside: 5 }, { outside: 5, local: 5 }]);
  });

  test('a context object keeps accessors, spreads and async methods in its factory', async () => {
    const source = `const ctx: any = {
      n: 1,
      a(x) { return outside + x + this.n; },
      get b() { return this.n + 1; },
      set b(v) { this.n = v; },
      ...spread,
      c: () => arrow,
      async d() { return outside; },
      __workletContextObject: true,
    };
    if (__DEV__) {}`;
    expect(
      await run(
        source,
        'globalThis.outside = 9; globalThis.spread = { sp: 1 }; globalThis.arrow = 11;',
        `await (async () => {
          const factory = ctx.__workletContextObjectFactory; const copy = factory(); copy.b = 5;
          return ['__workletContextObject' in ctx, ctx.a(1), ctx.b, ctx.sp, ctx.c(), copy.a(1), copy.n, copy.b, copy.sp, copy.c(), copy === ctx, ctx.n, Object.keys(factory.__closure).sort(), typeof factory.__workletHash, await copy.d(), typeof new Function('return ' + factory.__initData.code)()];
        })()`,
      ),
    ).toEqual([
      false,
      11,
      2,
      1,
      11,
      15,
      5,
      6,
      1,
      11,
      false,
      1,
      ['arrow', 'outside', 'spread'],
      'number',
      9,
      'function',
    ]);
  });

  test('a context object that uses imports and module state', async () => {
    expect(
      await run(
        "import { helper } from './dep'; const seen: number[] = []; const ctx: any = { run(v) { seen.push(helper(v)); return seen.length; }, __workletContextObject: true, late: 2 };",
        '',
        '[ctx.run(1), ctx.__workletContextObjectFactory().run(2), seen, ctx.__workletContextObjectFactory().late]',
        { 'dep.ts': 'export const helper = (v: number) => v * 2;' },
      ),
    ).toEqual([1, 2, [2, 4], 2]);
  });

  // The factory runs whenever the worklet is created, and its data reaches the app's users.
  test('a production build leaves out what only helps developers', async () => {
    const source = "function f() { 'worklet'; return outside; }";
    const probe =
      '[f(), Object.keys(f).sort(), Object.keys((f as any).__initData).sort(), typeof (f as any).__workletHash]';
    const production = ['--define:__DEV__=false', '--define:process.env.NODE_ENV="production"'];
    expect(await run(source, 'globalThis.outside = 1;', probe, {}, production)).toEqual([
      1,
      ['__closure', '__initData', '__workletHash'],
      ['code'],
      'number',
    ]);
    const development = ['--define:__DEV__=true', '--define:process.env.NODE_ENV="development"'];
    expect(await run(source, 'globalThis.outside = 1;', probe, {}, development)).toEqual([
      1,
      ['__closure', '__initData', '__pluginVersion', '__stackDetails', '__workletHash'],
      ['code', 'location'],
      'number',
    ]);
  });

  test('a worklet class next to a default export of a variable', async () => {
    expect(
      await run(
        "import App from './app'; const C = (App as any)();",
        '',
        '[new C().m(), new (C.C__classFactory())().m()]',
        {
          'app.ts':
            'class C { __workletClass = true; m() { return 4; } }\nconst App = () => C;\nexport default App;',
        },
      ),
    ).toEqual([4, 4]);
  });

  test('a worklet class rebuilds itself from its factory', async () => {
    expect(
      await run(
        'class C { __workletClass = true; m() { return outside + new Outer().x; } }\nif (__DEV__) {}',
        'globalThis.outside = 7; globalThis.Outer = class { x = 8; };',
        '(() => { const K = (C as any).C__classFactory(); return [new C().m(), new K().m(), K === C]; })()',
      ),
    ).toEqual([15, 15, false]);
  });
});
