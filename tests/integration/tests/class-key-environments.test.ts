import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

const programs = {
  // Each key reads an unbound name. The generator body and the field
  // initializer move into their own functions before key lowering runs.
  'external names inside moved classes': `
globalThis.keyName = 'ready';
(async () => {
  await (async () => {
    for await (const Type of (async function* () {
      yield class { [keyName] = 23; };
    })()) console.log(new Type().ready);
  })();
  await (async () => {
    class C { z = { ...(class { static [Object] = 17; }) }; }
    console.log(new C().z[Object]);
  })();
})();
`,
};

describe('evaluation of computed class keys', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  for (const [name, program] of Object.entries(programs)) {
    test.each(['es5', 'es2015', 'es2017', 'es2021', 'react-native'])(
      name + ' %s',
      async (target) => {
        const fixture = await createFixture({ 'entry.cjs': program });
        cleanup = fixture.cleanup;
        const entry = join(fixture.dir, 'entry.cjs');
        const expected = await runNode(entry);
        expect(expected.stderr).toBe('');
        expect(expected.stdout).not.toBe('');
        const kind = target === 'react-native' ? '--platform=react-native' : '--target=' + target;
        for (const args of [[], ['--minify']]) {
          const out = join(fixture.dir, 'out.cjs');
          const built = await runZntc(['--bundle', entry, kind, ...args, '-o', out]);
          expect(built.exitCode, built.stderr).toBe(0);
          const ran = await runNode(out);
          expect(ran.stderr).toBe('');
          expect(ran.stdout).toBe(expected.stdout);
        }
      },
    );
  }
});
