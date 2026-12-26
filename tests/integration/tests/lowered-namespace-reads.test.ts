import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// `lib.f(await x)` reads `lib.f` before the pause and calls it after, and `lib?.f` tests `lib`. The
// output for old targets read `lib` as a value for that, but had no object of that name.
const FILES = {
  'package.json': '{"type":"module"}',
  'lib.js': `import * as inner from './part.js'; export * from './part.js'; export { inner };`,
  'part.js': "export const join = (...list) => list.join('-'); export const none = undefined;",
  'common.cjs':
    'exports.name = "common"; exports.read = function (...l) { return this.name + l; };',
};
const CASES: Record<string, string> = {
  await: "import * as lib from './lib.js'; (async (x) => console.log(lib.join(x, await 3)))(1);",
  'a spread': `import * as lib from './lib.js';
    (async (...a) => console.log(lib.join(...a, await 3, ...a)))(1, 2);`,
  yield: `import * as lib from './lib.js';
    function* f() { return lib.join(1, yield, lib.join(yield)); }
    const i = f(); i.next(); i.next('a'); console.log(i.next('b').value);`,
  'an optional call': `import * as lib from './lib.js';
    (async () => console.log(lib.join?.(1, await 2), lib.none?.(await 3)))();`,
  'a name that is a namespace': `import { inner } from './lib.js';
    (async (x) => console.log(inner.join(x, await 3)))(1);`,
  'a CommonJS module': `import * as common from './common.cjs';
    (async () => console.log(common.read(1, await 2)))();`,
  'optional chains': `import * as lib from './lib.js'; import { inner, none } from './lib.js';
    console.log(lib?.join(1, 2), lib?.join?.(3), lib?.none?.(4), lib?.none?.a.b, lib?.inner?.join(5),
      inner?.join(6), inner?.join?.(7), inner?.none?.(), none?.(8), none?.a(9), typeof lib?.join);`,
  'optional chains behind a pause': `import * as lib from './lib.js'; import { inner } from './lib.js';
    (async (x) => console.log(lib?.join(x, await 2), inner?.join(x, await 3), lib?.none?.(await 4)))(1);`,
  'an async generator': `import * as lib from './lib.js';
    async function* f() { yield lib.join(await 1, yield 2, await 3); }
    (async () => { const r = []; for await (const x of f()) r.push(x); console.log(r.join()); })();`,
};

describe('a namespace that lowered code reads', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  for (const [name, entry] of Object.entries(CASES)) {
    test(name, async () => {
      const created = await createFixture({ ...FILES, 'entry.js': entry });
      cleanup = created.cleanup;
      const source = join(created.dir, 'entry.js');
      const native = await runNode(source);
      expect(native.stderr).toBe('');
      expect(native.stdout).not.toBe('');
      for (const target of ['es5', 'es2015', 'es2017', 'es2019'])
        for (const flags of [['--format=esm'], ['--format=cjs'], ['--format=esm', '--minify']]) {
          const label = [target, ...flags].join(' ');
          const file = join(created.dir, flags[0] === '--format=cjs' ? 'out.cjs' : 'out.mjs');
          const args = ['--bundle', source, `--target=${target}`, '-o', file, ...flags];
          const built = await runZntc(args);
          expect(built.exitCode, label + built.stderr).toBe(0);
          const result = await runNode(file);
          expect(result.stderr, label).toBe('');
          expect(result.stdout, label).toBe(native.stdout);
        }
    });
  }
});
