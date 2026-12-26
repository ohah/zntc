import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// 메서드가 함수가 되어도, 그 안의 화살표 함수와 클래스는 기본값에 쓰는 임시 변수를 자기 안에 둔다.
const programs: Record<string, string> = {
  'arrow function in a method': `const x = { m() { return (a = o?.y, b = o?.z) => a + b; } }; add(x.m()());`,
  pattern: `const x = { m() { return ([a] = o?.list, { b } = o?.inner) => a + b; } }; add(x.m()());`,
  'arrow function in a function in a method': `const x = { m() { return function () { return (a = o?.y) => a; }; } }; add(x.m()()());`,
  'class in a method': `const x = { m() { return class { constructor(a = o?.y) { this.a = a; } k(b = o?.z) { return this.a + b; } static s(c = o?.y) { return c; } }; } }; const C = x.m(); add(new C().k(), C.s());`,
  'generator method': `const x = { *m() { yield (a = o?.y, [b] = o?.list) => a + b; yield class { k(a = o?.z) { return a; } }; } }; const [f, C] = x.m(); add(f(), new C().k());`,
  'async method': `const x = { async m() { const f = async (a = o?.y, { b } = o?.inner) => (await a) + b; return f(); } }; add(await x.m());`,
  'method of a class': `class C { *m() { yield (a = o?.y, { b } = o?.inner) => a + b; } async n() { return ((a = o?.y, [b] = o?.list) => a * b)(); } } add([...new C().m()][0](), await new C().n());`,
  'computed name': `const x = { ['m' + 1]() { return (a = o?.y) => a; } }; add(x.m1()());`,
};
const source = `const o = { y: 1, z: 2, list: [3], inner: { b: 4 } };
const run = async (name, program) => {
  const out = [];
  await program((...values) => out.push(...values));
  console.log(name, out.map((value) => (typeof value === 'function' ? value() : value)).join());
};
${Object.entries(programs)
  .map(([name, program]) => `await run(${JSON.stringify(name)}, async (add) => {\n${program}\n});`)
  .join('\n')}
export {};`;

describe('defaults in functions of methods', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  const kinds = [
    '--format=iife --target=es5',
    '--format=iife --platform=react-native',
    '--format=esm --target=es2015',
  ];
  test.each(kinds.flatMap((kind) => [[kind], [kind, '--minify --keep-names']]))(
    '%s %s',
    async (...args) => {
      const fixture = await createFixture({ 'entry.mjs': source });
      cleanup = fixture.cleanup;
      const entry = join(fixture.dir, 'entry.mjs');
      const esm = args[0].includes('format=esm');
      const out = join(fixture.dir, esm ? 'out.mjs' : 'out.cjs');
      const built = await runZntc([
        '--bundle',
        entry,
        '-o',
        out,
        ...args.join(' ').trim().split(' '),
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      const ran = await runNode(out);
      expect(ran.stdout, ran.stderr).toBe((await runNode(entry)).stdout);
    },
  );
});
