import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// 대입 패턴의 기본값과 키는 한 번에 낮춘 뒤 `yield` 에서 나뉜다. `?.` 가 만든 변수는 한 단계에서 쓰이고 다음 단계에서
// 읽히므로 단계 함수 밖에 있어야 한다.
const values = [
  "'abc'?.[(PAUSE, 1)]",
  "none?.[(PAUSE, 1)] ?? 'none'",
  "'abc'?.at?.((PAUSE, 1))",
  'read()?.[(PAUSE, 0)]',
  "(none ?? 'xyz')?.[(PAUSE, 2)]",
  "'abc'?.[(PAUSE, 0)] + 'def'?.[(PAUSE, 1)]",
  "{ ...'abc'?.[(PAUSE, 1)] }[0]",
];
const patterns: Record<string, (value: string) => string> = {
  array: (value) => `[o] = [];`.replace('o]', `o = ${value}]`),
  object: (value) => `({ a: o = ${value} } = {});`,
  key: (value) => `({ [${value}]: o = 'default' } = { b: 'found' });`,
  nested: (value) => `[[o = ${value}] = []] = [];`,
  member: (value) => `{ const at = {}; [at.x = ${value}] = []; o = at.x; }`,
  second: (value) => `{ let a; [a = ${value}, o = ${value}] = []; o = a + o; }`,
  rest: (value) => `{ let rest; ({ a: o = ${value}, ...rest } = { z: 1 }); o += rest.z; }`,
  loop: (value) =>
    `for (const i of [0, 1]) { let a; const f = () => a; [a = ${value}] = []; o = i + f(); }`,
  caught: (value) => `try { [o = ${value}] = []; throw o; } catch (e) { o = 'caught ' + e; }`,
};
const lines = [
  'const none = undefined, read = () => [4];',
  'const steps = (it) => { let s, n = 0; while (!(s = it.next()).done) n++; console.log(n, s.value); };',
];
let printed = 0;
for (const pattern of Object.values(patterns))
  for (const value of values) {
    const body = (pause: string) => `let o; ${pattern(value.replaceAll('PAUSE', pause))} return o;`;
    lines.push(`steps((function* () { ${body('yield')} })());`);
    lines.push(`(async () => { ${body('await 0')} })().then((v) => console.log(v));`);
    printed += 2;
  }

describe('assigned patterns whose defaults pause', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  test.each(['es5', 'es2015', 'es2016', 'react-native'])('%s', async (target) => {
    const fixture = await createFixture({ 'entry.js': lines.join('\n') });
    cleanup = fixture.cleanup;
    const entry = join(fixture.dir, 'entry.js');
    const expected = (await runNode(entry)).stdout;
    expect(expected.trim().split('\n').length).toBe(printed);
    const kind = target === 'react-native' ? '--platform=react-native' : `--target=${target}`;
    for (const args of [[], ['--minify']]) {
      const out = join(fixture.dir, 'out.cjs');
      const built = await runZntc(['--bundle', entry, kind, ...args, '-o', out]);
      expect(built.exitCode, built.stderr).toBe(0);
      expect((await runNode(out)).stdout, [target, ...args].join(' ')).toBe(expected);
    }
  });
});
