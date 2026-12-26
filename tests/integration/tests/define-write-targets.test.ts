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
