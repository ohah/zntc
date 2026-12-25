import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { buildAndRunEntries, createFixture, OUTPUT_LAYOUTS } from './helpers';

// A barrel passes the names of CommonJS files on. The file that reads them can run in a function,
// when require() or import() loads it, while its own functions are outside of that function.
describe('names of a CommonJS file that come through a barrel', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  beforeAll(async () => {
    fixture = await createFixture({
      'package.json': '{ "type": "module" }',
      'one.cjs': 'exports.a = 1; exports.b = 2; exports.unread = 3;',
      'two.cjs': 'module.exports = function two() { return 4; }; module.exports.a = 5;',
      'named.js': `export { a, b as c } from './one.cjs'; export { default as two } from './two.cjs';`,
      'star.js': `export * from './one.cjs';`,
      'bound.js': `import { b } from './one.cjs'; import two from './two.cjs'; export { b as bound, two as own };`,
      'reader.js': `import { a, c, two } from './named.js'; import { b } from './star.js'; import { bound, own } from './bound.js';
        export function names() { return [a, c, two(), b, bound, own()].join(); }`,
      // The same names for other things.
      'other.js': `import { a } from './far-other.js'; const c = 'c', b = 'b'; export const other = () => [a, c, b].join();`,
      'far-other.js': `export { a } from './two.cjs';`,
      'static.js': `import { names } from './reader.js'; import { other } from './other.js'; console.log(names(), other());`,
      'dynamic.js': `Promise.all([import('./reader.js'), import('./other.js')]).then(([r, { other }]) => console.log(r.names(), other()));`,
      'required.cjs': `const { names } = require('./reader.js'); const { other } = require('./other.js'); console.log(names(), other());`,
    });
  });
  afterAll(() => fixture.cleanup());

  for (const layout of OUTPUT_LAYOUTS) {
    for (const args of [[], ['--minify']]) {
      for (const entry of ['static.js', 'dynamic.js', 'required.cjs']) {
        test([entry, ...layout, ...args].join(' '), async () => {
          const [output] = await buildAndRunEntries(fixture.dir, [entry], layout, args);
          expect(output.trim()).toBe('1,2,4,2,2,4 5,c,b');
        });
      }
    }
  }
});
