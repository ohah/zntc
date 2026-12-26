import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// 클래스 식의 부모가 전역 이름을 읽는 식이고 파일에서 그 앞에 낮출 것이 없으면, 그 이름을 읽는 자리가 클래스
// 안에 남아 빌드가 멈췄다. 그래서 프로그램마다 파일이 따로 있다.
const bases = {
  parentheses: '(Map)',
  sequence: '(0, Map)',
  condition: '(1 ? Map : Set)',
  member: 'globalThis.Map',
  fallback: '(null || Map)',
  assignment: '(globalThis.kept = Map)',
  call: 'Object(Map)',
  'another class': '(class extends (Map) {})',
};
const places = {
  argument: (c: string) => `show(${c});`,
  'new expression': (c: string) => `show(new (${c})().constructor);`,
  property: (c: string) => `const o = { C: ${c} }; show(o.C);`,
  arrow: (c: string) => `const make = () => ${c}; show(make());`,
  'default value': (c: string) => `function k(C = ${c}) { show(C); } k();`,
  loop: (c: string) => `for (const i of [1]) { show(${c}, i); }`,
  'after await': (c: string) => `(async () => { await 1; show(${c}); })();`,
  'own name': (c: string) => `show(${c.replace('class', 'class Named')});`,
};
const show =
  'function show(C) { const c = new C([[1, 2]]); console.log(C.name, c.size, c.a, c.m(), c instanceof Map); }';
const body = '{ a = 1; m() { return super.get(1); } }';

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('class expressions with an expression of global names as base', () => {
  const programs = [
    ...Object.entries(bases).map(([name, base]) => [
      name,
      places.argument(`class extends ${base} ${body}`),
    ]),
    ...Object.entries(places).map(([name, place]) => [name, place(`class extends (Map) ${body}`)]),
  ];
  test.each(programs)('%s', async (_name, code) => {
    const fixture = await createFixture({ 'main.js': `${code}\n${show}\n` });
    cleanup = fixture.cleanup;
    const main = join(fixture.dir, 'main.js');
    const out = join(fixture.dir, 'out.cjs');
    const expected = (await runNode(main)).stdout;
    for (const target of ['--target=es5', '--platform=react-native']) {
      for (const args of [[], ['--minify']]) {
        const built = await runZntc(['--bundle', main, target, ...args, '-o', out]);
        expect(built.exitCode, built.stderr).toBe(0);
        expect((await runNode(out)).stdout, [target, ...args].join(' ')).toBe(expected);
      }
    }
  });
});
