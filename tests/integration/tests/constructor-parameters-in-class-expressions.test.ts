import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// 클래스 식은 생성자 함수 하나로 낮춰질 수 있다. 매개변수에 기본값이나 패턴이 남는 함수 안에는 "use strict" 를
// 쓸 수 없다. 쓰면 번들 전체가 문법 오류가 된다.
const parameters: Record<string, [string, string]> = {
  none: ['', ''],
  plain: ['a', '1'],
  default: ['a = 2', ''],
  pattern: ['{ a }', '{ a: 3 }'],
  'pattern with a default': ['{ a = 4 } = {}', ''],
  array: ['[a, ...b]', '[5, 6]'],
  rest: ['...a', '7, 8'],
  'rest in a pattern': ['{ a, ...b }', '{ a: 9, b: 10 }'],
  'default that reads another': ['c, a = c', '11'],
};
const bodies = [
  'this.a = typeof a === "undefined" ? 0 : a;',
  'this.a = () => this; this.b = arguments.length;',
];
const classes = [
  (body: string) => `class { ${body} }`,
  (body: string) => `class Named { ${body} }`,
  (body: string) => `class Named { ${body} static me() { return Named; } }`,
  (body: string) => `class Named { ${body} me = Named.name; }`,
  (body: string) => `class { x = 1; ${body} }`,
  (body: string) => `class extends Base { ${body.replace('{ this', '{ super(); this')} }`,
];
const lines = [
  'class Base { base = 1; }',
  'const show = (made) => JSON.stringify([Object.keys(made), made.a, made.constructor.length, made.constructor.name]);',
  // 클래스 코드는 언제나 strict 이다.
  'const strict = new (class { constructor(a = 1) { this.f = function () { return this === undefined; }; } })(); console.log((0, strict.f)());',
];
for (const [list, given] of Object.values(parameters))
  for (const body of bodies)
    for (const made of classes) {
      const text = made(`constructor(${list}) { ${body} }`);
      lines.push(`{ const K = ${text}; console.log(${lines.length}, show(new K(${given}))); }`);
      lines.push(`{ console.log(${lines.length}, show(new (${text})(${given}))); }`);
      lines.push(
        `{ let error; try { ((x) => x)(${text})(${given}); } catch (caught) { error = caught; } console.log(${lines.length}, error instanceof TypeError); }`,
      );
    }

describe('parameters of constructors in class expressions', () => {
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
    const kind = target === 'react-native' ? '--platform=react-native' : `--target=${target}`;
    for (const args of [[], ['--minify', '--keep-names']]) {
      const out = join(fixture.dir, 'out.cjs');
      const built = await runZntc(['--bundle', entry, kind, '--format=iife', '-o', out, ...args]);
      expect(built.exitCode, built.stderr).toBe(0);
      const ran = await runNode(out);
      expect(ran.stdout, ran.stderr).toBe(expected);
    }
  });
});
