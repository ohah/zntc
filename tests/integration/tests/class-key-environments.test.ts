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
  // Inlining the two arrows leaves x at the point that evaluates the key.
  // All constructors run after the loop and must still read different keys.
  'arrow calls in repeated class keys': `
let read;
class Saved { [(read = () => Saved, 'own')] = 1; }
console.log(read() === Saved, new Saved().own);
const classes = [];
for (let x = 0; x < 3; x++)
  classes.push(class Local {
    [('a' + x)] = () => 42;
    [(() => 'b' + x)()] = function() {};
    [(() => 'c' + x)()]() { return 3; }
  });
let i = 0;
while (++i <= 3) {
  class Declared { ['d' + i] = 5; }
  classes.push(Declared);
}
console.log(JSON.stringify(classes.map((Type, index) => {
  const o = new Type();
  return index < 3 ? [Object.keys(o), o['a' + index].name, o['b' + index].name, o['c' + index]()] : Object.keys(o);
})));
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
