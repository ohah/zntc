import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// 객체 메서드의 `super` 는 매개변수 기본값에서도 그 객체의 것이다. 바깥 클래스의 `super` 가 아니다.
const programs: Record<string, string> = {
  'async method': `class A { get s() { return "class"; } t() { return "class"; } } class B extends A { async m() { const x = { __proto__: { s: "object", t() { return "object"; } }, k(a = super.s, b = super.t()) { return a + b + super.s; } }; return x.k() + super.s; } } add(await new B().m());`,
  'without a prototype of its own': `class A { get s() { return "class"; } } class B extends A { async m() { return { k(a = super.s) { return String(a); } }.k(); } } add(await new B().m());`,
  setter: `class A { get s() { return "class"; } } class B extends A { async m() { let r; const x = { __proto__: { s: "object" }, set k([v, a = super.s]) { r = v + a; } }; x.k = [1]; return r; } } add(await new B().m());`,
  'static block': `let r; class A { static s = "class"; } class B extends A { static { r = { __proto__: { s: "object" }, k(a = super.s) { return a; } }.k() + super.s; } } add(r);`,
  field: `class A { s = 1; get t() { return "class"; } } class B extends A { f = { __proto__: { t: "object" }, k(a = super.t) { return a; } }.k() + super.t; } add(new B().f);`,
};
const source = `const run = async (name, program) => {
  const out = [];
  await program((...values) => out.push(...values));
  console.log(name, out.map((value) => (typeof value === 'function' ? value() : value)).join());
};
${Object.entries(programs)
  .map(([name, program]) => `await run(${JSON.stringify(name)}, async (add) => {\n${program}\n});`)
  .join('\n')}
export {};`;

describe('super in defaults of object methods', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  const kinds = [
    '--format=esm --target=es2015',
    '--format=esm --target=es2016',
    '--format=iife --target=es2021',
    '--format=iife --target=es5',
    '--format=iife --platform=react-native',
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
