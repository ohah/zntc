import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// 정적 블록 자체에는 `await` 를 쓸 수 없지만, 그 안의 async 함수는 쓸 수 있다.
const programs: Record<string, string> = {
  'arrow function': `class C { static { this.done = (async (value) => { const read = await value; return read + 1; })(1); } } add(await C.done);`,
  'expression body': `class C { static { this.done = (async (value) => await value)(2); } } add(await C.done);`,
  nested: `class C { static { this.done = (async () => { const inner = async (value) => (await value) * 2; for await (const x of [1, 2]) add(await inner(x)); return () => 5; })(); } } add(await C.done);`,
  'other functions': `class C { static { this.a = (async function () { return await 1; })(); this.b = { async m() { return await 2; } }.m(); } } add(await C.a, await C.b);`,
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

describe('await in functions of static blocks', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  const kinds = [
    '--format=esm',
    '--format=iife --target=es2017',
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
