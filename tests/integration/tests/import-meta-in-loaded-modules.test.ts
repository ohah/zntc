import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { buildAndRunEntries, createFixture, OUTPUT_LAYOUTS } from './helpers';

// An ES module that `import()` or `require()` loads runs in a function. In an
// output that is an ES module its `import.meta` stays what it is there: the bundle
// asked for `require` and `__filename` instead, which it does not have. A module
// like this often makes its own `require`, next to the one of the bundle: `css-tree`.
const FILES = {
  'package.json': '{"type":"module"}',
  'data.json': '{"data":"data"}',
  'one.js': `import { createRequire } from 'node:module';
import path, { join as j } from 'node:path';
import * as os from 'node:os';
import 'node:url';
const load = createRequire(import.meta.url);
const sep = 'own';
export const one = () => [load('path') === path, j('a', 'b'), typeof os.cpus, sep, import.meta.url.slice(0, 7)].join();`,
  // The same names for other things.
  'two.js': `import { sep, basename as j } from 'node:path';
const createRequire = 'mine', os = 'too';
export const two = () => [j('c/d') + (sep.length === 1), createRequire, os].join();`,
  'static.js':
    "import { one } from './one.js'; import { two } from './two.js'; console.log(one(), two());",
  'dynamic.js':
    "Promise.all([import('./one.js'), import('./two.js')]).then(([a, b]) => console.log(a.one(), b.two()));",
  'required.cjs':
    "const { one } = require('./one.js'); const { two } = require('./two.js'); console.log(one(), two());",
};

describe('import.meta in a loaded module', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  for (const layout of OUTPUT_LAYOUTS.filter(
    ([, format]) => format === 'esm' || format === 'cjs',
  )) {
    for (const args of [[], ['--minify']]) {
      test([...layout, ...args].join(' '), async () => {
        const created = await createFixture(FILES);
        cleanup = created.cleanup;
        for (const entry of ['static.js', 'dynamic.js', 'required.cjs']) {
          const [output] = await buildAndRunEntries(created.dir, [entry], layout, args);
          expect(output.trim(), entry).toBe(
            `true,${join('a', 'b')},function,own,file:// dtrue,mine,too`,
          );
        }
      });
    }
  }
});
