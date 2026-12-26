import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// define 의 값에는 쓸 수 없다. `globalThis.__DEV__ = 1` 이 `false = 1` 이 되어 파일 전체가 문법 오류였고,
// `other.__DEV__ ??= 1` 은 낮출 때 속성 이름까지 `other.false` 가 되었다.
const code = `
  const other = { __DEV__: undefined }, g = globalThis;
  globalThis.__DEV__ = 1; const first = g['__DEV__'];
  globalThis.__DEV__++; globalThis.__DEV__ += 2; --globalThis.__DEV__; const second = g['__DEV__'];
  [globalThis.__DEV__] = [5]; const third = g['__DEV__'];
  ({ a: globalThis.__DEV__ = 6, ...globalThis.rest } = { b: 1 }); const fourth = g['__DEV__'];
  for (globalThis.__DEV__ of [7]); for (globalThis.__DEV__ in { k: 1 }); const fifth = g['__DEV__'];
  (globalThis.__DEV__) = null; globalThis.__DEV__ ??= 8; const sixth = g['__DEV__'];
  other.__DEV__ ??= 9; other.__DEV__ **= 2; const has = Object.keys(other).join();
  const gone = delete globalThis.__DEV__;
  console.log(JSON.stringify([first, second, third, fourth, fifth, sixth, other['__DEV__'], has, gone, '__DEV__' in g]));
  console.log(globalThis.__DEV__, typeof __DEV__, __DEV__ ? 'yes' : 'no', window?.__DEV__);`;

describe('a define whose name is written to', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  for (const args of [
    [],
    ['--minify'],
    ['--target=es2015'],
    ['--target=es5'],
    ['--platform=react-native'],
  ]) {
    test(`keeps the name there, ${args.join(' ') || 'no options'}`, async () => {
      const fixture = await createFixture({ 'entry.js': code });
      cleanup = fixture.cleanup;
      const out = join(fixture.dir, 'out.cjs');
      const entry = join(fixture.dir, 'entry.js');
      const rest = ['--define:__DEV__=false', '--format=iife', '-o', out, ...args];
      const built = await runZntc(['--bundle', entry, ...rest]);
      expect(built.exitCode, built.stderr).toBe(0);
      const lines = (await runNode(out)).stdout.split('\n');
      expect(JSON.parse(lines[0])).toEqual([1, 3, 5, 6, 'k', 8, 81, '__DEV__', true, false]);
      expect(lines[1]).toBe('false boolean no false');
    });
  }
});

// define 은 전역 이름의 값이다. 같은 이름의 지역 변수·매개변수·import 는 다른 것이다. TypeScript 의 `declare` 는
// 전역 이름의 형식을 알릴 뿐이라 바뀐다.
const locals = `
  import { __DEV__ as passed } from './env.ts';
  declare const __DEV__: boolean;
  const seen: unknown[] = [__DEV__, passed];
  { let __DEV__ = 3; seen.push(__DEV__, typeof __DEV__, { __DEV__ }); __DEV__++; seen.push(__DEV__); }
  function parameter(__DEV__: number) { return [__DEV__, () => __DEV__ + 1].map((x) => (typeof x === 'function' ? x() : x)); }
  for (const __DEV__ of [5]) seen.push(__DEV__);
  try { throw 6; } catch (__DEV__) { seen.push(__DEV__); }
  { class __DEV__ {} seen.push(typeof __DEV__); }
  seen.push(parameter(7), (() => __DEV__)());
  console.log(JSON.stringify(seen));`;

test.each([[], ['--minify'], ['--target=es5'], ['--platform=react-native']])(
  'a define leaves local names alone, %p',
  async (...args) => {
    const fixture = await createFixture({
      'entry.ts': locals,
      'env.ts': 'export const __DEV__ = 4;',
    });
    try {
      const out = join(fixture.dir, 'out.cjs');
      const built = await runZntc([
        '--bundle',
        join(fixture.dir, 'entry.ts'),
        '--define:__DEV__=false',
        '--format=iife',
        '-o',
        out,
        ...args.flat(),
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      expect(JSON.parse((await runNode(out)).stdout)).toEqual([
        false,
        4,
        3,
        'number',
        { __DEV__: 3 },
        4,
        5,
        6,
        'function',
        [7, 8],
        false,
      ]);
    } finally {
      await fixture.cleanup();
    }
  },
);

// 사슬의 첫 이름이 프로그램의 것이면 그것을 읽는다. `{ __DEV__ }` 는 이름이 남고 값만 바뀐다. 이름표는 값이 아니다.
const chains = `
  import * as own from './own.js';
  const seen = [process.env.NODE_ENV, globalThis.process?.env?.NODE_ENV, { __DEV__ }, { a: 1, __DEV__, b: { __DEV__ } }];
  { const process = { env: { NODE_ENV: 'local' } }; seen.push(process.env.NODE_ENV, process?.env?.NODE_ENV); }
  seen.push(((process) => process.env.NODE_ENV)({ env: { NODE_ENV: 'parameter' } }), own.VERSION, { own }.own.VERSION);
  __DEV__: for (;;) { for (;;) break __DEV__; }
  __DEV__: for (const x of [1, 2]) { if (x) continue __DEV__; }
  { const __DEV__ = 'local'; seen.push({ __DEV__ }); }
  console.log(JSON.stringify(seen));`;

test.each([[], ['--minify'], ['--target=es5'], ['--platform=react-native']])(
  'a define stands for global names only, %p',
  async (...args) => {
    const fixture = await createFixture({
      'entry.js': chains,
      'own.js': "export const VERSION = 'import';",
    });
    try {
      const out = join(fixture.dir, 'out.cjs');
      const defines = [
        '--define:__DEV__=false',
        '--define:process.env.NODE_ENV="test"',
        '--define:own.VERSION="define"',
      ];
      const built = await runZntc([
        '--bundle',
        join(fixture.dir, 'entry.js'),
        ...defines,
        '--format=iife',
        '-o',
        out,
        ...args.flat(),
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      expect(JSON.parse((await runNode(out)).stdout)).toEqual([
        'test',
        'test',
        { __DEV__: false },
        { a: 1, __DEV__: false, b: { __DEV__: false } },
        'local',
        'local',
        'parameter',
        'import',
        'import',
        { __DEV__: 'local' },
      ]);
    } finally {
      await fixture.cleanup();
    }
  },
);

// 클래스 필드의 이름은 값이 아니다. `static __DEV__ = 1` 이 `static false = 1` 이 되었다.
test.each([[], ['--minify'], ['--target=es2021'], ['--target=es5']])(
  'a define leaves the names of class fields alone, %p',
  async (...args) => {
    const fixture = await createFixture({
      'entry.js': `
        class Flags { __DEV__ = __DEV__; static __DEV__ = 'static'; [String(__DEV__)] = 'computed'; }
        console.log(JSON.stringify([new Flags(), Flags['__DEV__'], Object.keys(Flags)]));`,
    });
    try {
      const out = join(fixture.dir, 'out.cjs');
      const entry = join(fixture.dir, 'entry.js');
      const options = ['--define:__DEV__=false', '--format=iife', '-o', out, ...args.flat()];
      const built = await runZntc(['--bundle', entry, ...options]);
      expect(built.exitCode, built.stderr).toBe(0);
      expect(JSON.parse((await runNode(out)).stdout)).toEqual([
        { __DEV__: false, false: 'computed' },
        'static',
        ['__DEV__'],
      ]);
    } finally {
      await fixture.cleanup();
    }
  },
);
