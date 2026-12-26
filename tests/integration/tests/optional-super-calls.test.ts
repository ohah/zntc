import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// `super.method?.()` 는 부모에 그 메서드가 없으면 부르지 않는다. 클래스는 낮추고 `?.` 는 지원하는 타겟도 마찬가지다.
const programs: Record<string, string> = {
  method: `class A { hi(v) { return this.n + v; } static hi(v) { return "s" + v; } } class B extends A { n = 1; hi(v) { return super.hi?.(v); } no(v) { return String(super.no?.(add("never"))); } static hi(v) { return super.hi?.(v); } static no() { return String(super.no?.()); } } add(new B().hi(2), new B().no(), B.hi(3), B.no());`,
  'computed name': `class A { hi(v) { return this.n + v; } } class B extends A { n = 1; hi(v) { return super['h' + 'i']?.(v); } no() { return String(super['n' + 'o']?.()); } } add(new B().hi(2), new B().no());`,
  chain: `class A { hi() { return { a: { b: this.n } }; } } class B extends A { n = 1; hi() { return super.hi?.().a.b; } no() { return String(super.no?.().a.b); } at() { return super.hi?.()["a"]?.b; } } add(new B().hi(), new B().no(), new B().at());`,
  'spread arguments': `class A { hi(...v) { return v.join("-") + this.n; } } class B extends A { n = 1; hi(...v) { return super.hi?.(...v, 9); } no(...v) { return String(super.no?.(...v)); } } add(new B().hi(2, 3), new B().no(4));`,
  'without a base': `class B { no() { return String(super.no?.()); } name() { return typeof super.toString?.(); } } add(new B().no(), new B().name());`,
  'arrow function and async method': `class A { async hi(v) { return this.n + (await v); } } class B extends A { n = 1; async hi(v) { const f = () => super.hi?.(v); return (await f()) + (await super.hi?.(v)); } async no() { await 1; return String(super.no?.()); } } add(await new B().hi(2), await new B().no());`,
  object: `const base = { hi(v) { return this.n + v; } }; const x = { __proto__: base, n: 1, hi(v) { return super.hi?.(v); }, no() { return String(super.no?.()); } }; add(x.hi(2), x.no());`,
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

describe('optional calls of super methods', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  const kinds = [
    '--format=iife --platform=react-native',
    '--format=iife --target=es5',
    '--format=esm --target=es2017',
    '--format=esm',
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
