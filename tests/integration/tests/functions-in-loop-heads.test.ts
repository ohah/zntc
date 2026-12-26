import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// `for (let …)` 의 머리에 있는 함수도 본문의 함수처럼 자기 반복의 변수를 잡는다. 첫 부분의 함수만 반복이 바꾸지 않는 처음 변수를 잡는다.
const programs: Record<string, string> = {
  'behind the condition': `for (let i = 0; i < 2; add(() => i), i++) {}`,
  'behind the condition, with a body': `for (let i = 0; i < 4; i++, add(() => i)) { if (i === 1) continue; add(() => i * 10); i++; }`,
  'in the condition': `for (let i = 0; add(() => i), i < 3; i++) {}`,
  'condition that counts': `for (let i = 3; add(() => i), i--; ) if (i === 1) break;`,
  'in the first part': `for (let i = 0, f = () => i; i < 2; i++) add(f, f());`,
  'in the first part, writing': `for (let i = 0, f = () => ++i; i < 3; i++) add(f, () => i, f());`,
  everywhere: `for (let i = 0, f = () => i; add(() => i), i < 2; add(() => i), i++) add(f, () => i);`,
  'two variables': `for (let i = 0, s = 'a', f = () => i + s; i < 2; add(() => i + s), i++, s += 'b') add(f);`,
  pattern: `for (let { a, b: [c] } = { a: 0, b: [1] }, f = () => a + c; a < 2; add(() => a + c), a++, c += 2) add(f);`,
  'names of functions': `for (let f = () => 1, n = 0; n < 2; n++, add(() => f()), f = () => n) add(f.name, f);`,
  'class in the head': `for (let i = 0; i < 2; add(class { static s = i; }.s), add(((C) => () => new C().f)(class { f = i; })), i++) {}`,
  labels: `outer: for (let i = 0; i < 3; i++, add(() => i)) { for (let j = 0; add(() => i + ":" + j), j < 3; j++) { if (j === 1) continue outer; if (i === 1) break outer; } }`,
  return: `add((() => { for (let i = 0; add(() => i), i < 5; i++) { switch (i) { case 0: continue; case 2: return "r" + i; } } })());`,
  'inside of a loop': `for (const a of [1, 2]) for (let i = 0, x = a, f = () => x + i; i < 2; add(() => a + x + i), i++) add(f);`,
  'outer variable in an inner head': `for (let a = 0; a < 2; a++) for (let i = 0, f = () => i; add(() => a), i < 2; i++) add(f);`,
  'label of a loop over a global': `globalThis.table = { ab: 1, cd: 2 }; first: for (const key in table) { add(() => key); continue first; } second: for (const [a, f = () => a] in table) { add(f); continue second; } delete globalThis.table;`,
  'constants inside of a loop': `for (const a of [1, 2]) for (const x = a, o = { n: 0 }, f = () => x; o.n < 1; o.n++) add(f);`,
  'this and arguments': `(function () { for (let i = 0, f = () => this.k + arguments[0] + i; i < 2; add(() => this.k + arguments[0] + i), i++) add(f); }).call({ k: "k" }, 7);`,
  'too early': `try { for (let f = () => i, i = f(); i < 1; i++) {} } catch (e) { add(e.name); } try { for (let i = i + 1; i < 1; add(() => i), i++) {} } catch (e) { add(e.name); }`,
  await: `for (let i = await 0, f = () => i; await 1, add(() => i), i < 2; add(() => i), i += await 1) { await 2; add(f, () => i); }`,
  yield: `const steps = (function* () { for (let i = yield 1, f = () => i; i < 2; add(() => i), i++) { add(f); yield i; } })(); steps.next(); while (!steps.next(0).done);`,
  'pattern of for-of': `for (const [a, f = () => a] of [[1], [2]]) add(f); for (let { a, f = () => a++ } of [{ a: 1 }, { a: 5 }]) add(f, f);`,
  'pattern of for-in': `for (const [a] in { ab: 1, cd: 2 }) add(() => a); for (const { length, f = () => length } in { ab: 1, c: 2 }) { const twice = length * 2; add(f, () => twice); }`,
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

describe('functions in the head of a loop', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  const kinds = [
    '--format=iife --target=es5',
    '--format=esm --target=es5',
    '--format=iife --platform=react-native',
    '--format=cjs --target=es2015',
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
