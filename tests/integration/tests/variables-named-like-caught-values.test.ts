import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// `catch (e) { var e = 1; }` 의 `var` 는 함수의 변수를 선언하지만 값은 catch 의 `e` 에 들어간다.
const programs: Record<string, string> = {
  'function in a loop': `for (const a of [1, 2]) { add(() => a); try { throw 1; } catch (x) { var x = a, y = x + 1; add(() => x); } add(() => typeof x + y); }`,
  nested: `for (const a of [1, 2]) { add(() => a); try { throw 1; } catch (x) { try { throw 2; } catch (x) { var x = 3; add(x); } add(x); } add(typeof x); }`,
  generator: `add(...(function* () { try { throw 1; } catch (x) { var x = 2; yield x; } yield typeof x; x = 3; yield x; })());`,
  'head of a loop': `add(...(function* () { try { throw 1; } catch (x) { for (var i = 0, x = 5; i < 2; i++) yield x + i; for (var x in { k: 1 }) yield x; yield x; } yield typeof x; })());`,
  async: `try { throw 1; } catch (x) { var x = (await x) + 1; await 0; add(x); } add(typeof x);`,
  'async in a loop': `for (const k of [1, 2]) { try { throw k; } catch (e) { var e = (await e) + k, f = () => e; add(e, f); } add(typeof e, () => k); }`,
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

describe('variables with the name of the caught value', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  const kinds = [
    '--format=iife --target=es5',
    '--format=esm --target=es5',
    '--format=iife --platform=react-native',
    '--format=iife --target=es2015',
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
