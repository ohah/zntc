import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// strict 소스의 case 안 함수는 sloppy 출력에서 `let` 이 된다. 같은 switch 의 변수를 읽으면 그 변수가 보이는 곳에 있어야 한다.
const programs: Record<string, string> = {
  'let of the same case': `switch (1) { case 1: let y = "in"; function f() { return y; } add(f()); }`,
  'in a function': `const g = (k) => { switch (k) { case 1: let y = "in"; function f() { return y; } return f(); } }; add(g(1), String(g(2)));`,
  'other cases': `for (const k of [1, 2, 3, 4]) switch (k) { case 1: const y = k; class K { static s = y; } case 2: function f() { return y + K.s; } try { add(f()); } catch (e) { add(e.name); } break; case f && 3: add(typeof f); break; default: add(f.name); }`,
  'functions that use each other': `switch (1) { case 1: let y = 1; function f() { return h(); } function h() { return y++; } add(f(), h(), y); }`,
  'async and generator functions': `switch (1) { case 1: function* g() { yield 3; } async function a() {} function f() { return [...g()][0] + typeof a; } add(f()); }`,
  'compared value with the same name': `const m = (f) => { switch (f) { case 7: const y = f; function f() { return y; } } return typeof f; }; add(m(7)); const n = (k) => { switch (k()) { case 7: let y = 1; function k() { return y; } return k() + (y = 5) + k(); } }; add(n(() => 7));`,
  'in a loop': `for (const a of [1, 2]) switch (a) { default: let y = a; function f() { return y++; } add(f, f()); }`,
  'variable of the function itself': `switch (1) { case 1: let y = 1; function f(y) { return y; } add(f(3), y); }`,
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

describe('functions of a switch and its variables', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  const kinds = [
    '--format=esm',
    '--format=cjs',
    '--format=iife',
    '--format=iife --target=es2015',
    '--format=iife --target=es5',
    '--format=iife --platform=react-native',
    '--format=cjs --keep-names',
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
