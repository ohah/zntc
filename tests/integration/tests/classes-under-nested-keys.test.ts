import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// 키를 실행해야 아는 필드의 이름 없는 클래스는 그 키로 이름을 받는다. 그런 클래스가 서로 안에 있으면 안쪽 키를 담은
// 변수는 바깥 클래스가 끝나야 선언된다.
const values = {
  class: 'class {}',
  'class with a field': 'class { x = 1; }',
  'class with a static field': 'class { static x = 1; }',
  'class behind a key': 'class { static [key()] = class {}; }',
  'classes behind two keys': 'class { static [key()] = class { static [key()] = class {}; }; }',
  'named class': 'class Own { static [key()] = class {}; }',
  arrow: '() => {}',
};
const places: Record<string, (made: string) => string> = {
  declaration: (made) => `class A { static [key()] = ${made}; } show(A);`,
  expression: (made) => `show(class A { static [key()] = ${made}; });`,
  'after another key': (made) =>
    `class A { static [key('b')] = 1; static [key()] = ${made}; } show(A);`,
  method: (made) => `show({ m() { return class A { static [key()] = ${made}; }; } }.m());`,
  generator: (made) =>
    `show((function* () { yield class A { static [key()] = ${made}; }; })().next().value);`,
  'async function': (made) => `(async () => class A { static [key()] = ${made}; })().then(show);`,
};
const lines = [
  "const key = (name = 'k') => name;",
  "const show = (C) => { const names = []; for (let at = C; typeof at === 'function'; at = at.k) names.push(at.name); console.log(names.join()); };",
];
let printed = 0;
for (const place of Object.values(places))
  for (const made of Object.values(values)) {
    lines.push(`{ ${place(made)} }`);
    printed++;
  }

describe('names of classes behind keys inside each other', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  test.each(['es5', 'es2015', 'es2021', 'react-native'])('%s', async (target) => {
    const fixture = await createFixture({ 'entry.js': lines.join('\n') });
    cleanup = fixture.cleanup;
    const entry = join(fixture.dir, 'entry.js');
    const expected = (await runNode(entry)).stdout;
    expect(expected.trim().split('\n').length).toBe(printed);
    const kind = target === 'react-native' ? '--platform=react-native' : `--target=${target}`;
    for (const args of [[], ['--minify', '--keep-names']]) {
      const out = join(fixture.dir, 'out.cjs');
      const built = await runZntc(['--bundle', entry, kind, ...args, '-o', out]);
      expect(built.exitCode, built.stderr).toBe(0);
      expect((await runNode(out)).stdout, [target, ...args].join(' ')).toBe(expected);
    }
  });
});
