import { expect, test } from 'bun:test';
import { buildAndRunEntries, createFixture, OUTPUT_LAYOUTS } from './helpers';

// A file that requires itself gets what it has exported so far.
for (const layout of OUTPUT_LAYOUTS) {
  test.each([[], ['--minify']])(
    `a file that requires itself: ${layout.join(' ')} %s`,
    async (...args) => {
      const { dir, cleanup } = await createFixture({
        'package.json': '{ "type": "commonjs" }',
        'own.cjs': `exports.one = 1; exports.early = require('./own.cjs').two; exports.two = 2;
        exports.read = function () { return require('./own.cjs').two; };`,
        'replaced.cjs': `module.exports = function self() { return require('./replaced.cjs') === self; };`,
        'module.mjs': `export const one = 1; const self = () => require('./module.mjs'); export const read = () => self().one;`,
        'main.cjs': `const own = require('./own.cjs'); const module_ = require('./module.mjs');
        console.log(own.early, own.read(), require('./replaced.cjs')(), module_.read());`,
      });
      try {
        const [output] = await buildAndRunEntries(dir, ['main.cjs'], layout, args.filter(Boolean));
        expect(output.trim()).toBe('undefined 2 true 1');
      } finally {
        await cleanup();
      }
    },
  );
}
