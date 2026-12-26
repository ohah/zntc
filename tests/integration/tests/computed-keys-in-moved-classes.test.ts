import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// 계산된 키가 있는 클래스 식은 부모 식과 키를 먼저 임시 변수에 담는다. 클래스가 static 블록·static 필드·매개변수
// 기본값 안에 있으면 그 변수가 선언될 곳은 나중에 정해진다.
const bases = [
  '',
  ' extends Map',
  ' extends (0, Map)',
  ' extends mixin(Map)',
  ' extends holder.Base',
];
const members = [
  "['a' + n] = 1;",
  "['a' + n]() { return 1; }",
  "static ['s' + n] = 2; ['a' + n] = 1;",
  "x = 3; ['a' + n] = this.x;",
];
const places: Record<string, (made: string) => string> = {
  statement: (made) => `report(${made});`,
  // 키가 앞에 놓여도 클래스는 대입되는 이름을 받는다.
  assignment: (made) => `let Named; Named = ${made}; report(Named);`,
  'object property': (made) => `report({ inObject: ${made} }.inObject);`,
  'computed property': (made) => `report({ ['in' + n]: ${made} }.in1);`,
  'destructuring default': (made) => `const { inPattern = ${made} } = {}; report(inPattern);`,
  'static block': (made) => `class K { static { report(${made}); } }`,
  'static block of a class expression': (made) =>
    `const K = class { static { report(${made}); } };`,
  'static field': (made) => `class K { static x = ${made}; } report(K.x);`,
  field: (made) => `class K { x = ${made}; } report(new K().x);`,
  'parameter default': (made) => `(function (a = ${made}) { report(a); })();`,
  'default of an arrow': (made) => `((a = ${made}) => report(a))();`,
  'default in a pattern': (made) => `(({ a = ${made} }) => report(a))({});`,
  'optional call': (made) =>
    `(class { static { report((new (${made})().none?.(1), ${made})); } });`,
};
const lines = [
  'const n = 1, mixin = (B) => class extends B {}, holder = { Base: class { b = 4; } };',
  'const report = (C) => { const one = new C(); console.log(JSON.stringify([typeof one.a1, Object.keys(one).join(), C.s1, one instanceof Map, C.name])); };',
];
for (const place of Object.values(places))
  for (const base of bases)
    for (const member of members) lines.push(`{ ${place(`class${base} { ${member} }`)} }`);

describe('computed keys of classes whose code moves', () => {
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
