import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// 객체는 첫 필드가 계산되기 전에 private 메서드와 접근자를 모두 가진다. 클래스 안의 위치는 상관없다.
// static 도 같다: static 필드와 static 블록보다 먼저 있다.
const members = {
  field: 'x = this.#m(1) + this.#a;',
  method: '#m(v) { return v + 1; }',
  accessor: 'get #a() { return 10; } set #a(v) { this.set = v; }',
  'private field': '#f = [this.#m(2), this.#a = 5]; f() { return this.#f; }',
};
const statics = {
  field: 'static y = A.#s(1) + this.#t;',
  method: 'static #s(v) { return v + 2; }',
  accessor: 'static get #t() { return 20; }',
  block: 'static { this.z = [this.#s(3), A.#t]; }',
};
const orders = <T>(all: T[]): T[][] =>
  all.length < 2
    ? [all]
    : all.flatMap((one, at) => orders(all.toSpliced(at, 1)).map((rest) => [one, ...rest]));
const lines = [
  'const show = (A, a) => console.log(JSON.stringify([a.x, a.f?.(), a.set, a.w, A.y, A.z]));',
];
for (const base of ['', ' extends Object'])
  for (const form of [
    (body: string) => `class A${body}`,
    (body: string) => `const A = class A${body};`,
  ]) {
    for (const own of ['', `constructor() { ${base && 'super();'} this.w = this.#m(4); }`])
      for (const order of orders(Object.values(members)))
        lines.push(`{ ${form(`${base} { ${own} ${order.join(' ')} }`)} show(A, new A()); }`);
    for (const order of orders(Object.values(statics)))
      lines.push(`{ ${form(`${base} { ${order.join(' ')} }`)} show(A, new A()); }`);
  }

describe('private methods and accessors', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  for (const mode of ['bundle', 'transpile'])
    test.each(['es5', 'es2015', 'es2018', 'es2020', 'es2021', 'es2022', 'react-native'])(
      `stand before all fields, ${mode} %s`,
      async (target) => {
        const fixture = await createFixture({ 'entry.js': lines.join('\n') });
        cleanup = fixture.cleanup;
        const entry = join(fixture.dir, 'entry.js');
        const out = join(fixture.dir, mode === 'bundle' ? 'out.cjs' : 'out.mjs');
        const kind = target === 'react-native' ? '--platform=react-native' : `--target=${target}`;
        const built = await runZntc([
          ...(mode === 'bundle' ? ['--bundle', '--format=iife'] : []),
          entry,
          kind,
          '-o',
          out,
        ]);
        expect(built.exitCode, built.stderr).toBe(0);
        const ran = await runNode(out);
        expect(ran.stdout, ran.stderr).toBe((await runNode(entry)).stdout);
      },
    );
});
