import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// 필드의 값은 생성자로 옮겨지고, 생성자는 그 뒤에 방문된다. 값 안의 클래스가 두 번 낮춰지면 안 된다.
const inner = {
  'a static field': 'class { static k = 2; }',
  'a private field': 'class { #q = 3; static k = 4; g() { return this.#q; } }',
  'a private method': 'class { #m() { return 5; } g() { return this.#m(); } }',
  'a static block': 'class { static { this.k = 6; } }',
  'a name': 'class In { static k = In.name; }',
  'a base': 'class extends Base { x = 7; static k = super.name; }',
  'a function': '(() => class { static k = 8; #q = 9; g() { return this.#q; } })()',
  'a nested class': 'class { static k = class { static k = 10; }.k; p = class { #q = 11; }; }',
};
const others = [
  '',
  'static s = 1;',
  'static s = 1; x = 2;',
  'static { this.s = 1; }',
  '#m() { return 1; } static #t = 2;',
];
const lines = [
  'class Base {}',
  'const show = (C) => JSON.stringify([typeof C, C.k, Object.keys(new C()).join(), new C().g?.()]);',
];
for (const value of Object.values(inner))
  for (const other of others)
    for (const field of ['#p', 'p'])
      for (const own of ['', 'constructor() { this.own = 1; }'])
        for (const form of [
          (body: string) => `class C ${body}`,
          (body: string) => `const C = class ${body};`,
          (body: string) => `const C = ((x) => x)(class ${body});`,
        ])
          lines.push(
            `{ ${form(`{ ${other} ${field} = ${value}; ${own} get() { return this.${field}; } }`)} console.log(${lines.length}, show(new C().get()), Object.keys(new C()).join(), C.s); }`,
          );

describe('classes in the value of a field', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  test.each(['es5', 'es2015', 'es2019', 'es2021', 'es2022', 'react-native'])(
    '%s',
    async (target) => {
      const fixture = await createFixture({ 'entry.js': lines.join('\n') });
      cleanup = fixture.cleanup;
      const entry = join(fixture.dir, 'entry.js');
      const expected = (await runNode(entry)).stdout;
      const kind = target === 'react-native' ? '--platform=react-native' : `--target=${target}`;
      for (const args of [[], ['--minify', '--keep-names']]) {
        const out = join(fixture.dir, 'out.cjs');
        const built = await runZntc(['--bundle', entry, kind, '--format=iife', '-o', out, ...args]);
        expect(built.exitCode, built.stderr).toBe(0);
        const ran = await runNode(out);
        expect(ran.stdout, ran.stderr).toBe(expected);
      }
    },
  );
});
