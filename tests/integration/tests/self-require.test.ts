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

// The same for ES modules, whether a function wraps them (what `require` and React Native ask for)
// or not.
for (const layout of OUTPUT_LAYOUTS) {
  const forms = [[], ['--minify']];
  if (layout.join() === 'single,iife') {
    const native = '--platform=react-native';
    forms.push(['--dev'], ['--dev', '--minify'], [native], [native, '--minify'], [native, '--dev']);
  }
  for (const args of forms)
    test(`a file that imports itself: ${[...layout, ...args].join(' ')}`, async () => {
      const own = `import * as self from './NAME'; import own, { count as again, call as run } from './NAME';
        console.log(run()); export function call() { return 'called'; }
        export let count = 1; export default function () { return own === self.default; } count = 2;
        console.log(again, self.count, own(), Object.keys(self).join());`;
      const { dir, cleanup } = await createFixture({
        'package.json': '{ "type": "commonjs" }',
        'imported.mjs': own.replaceAll('NAME', 'imported.mjs'),
        'required.mjs': own.replaceAll('NAME', 'required.mjs'),
        'main.mjs': "import './imported.mjs'; import './other.cjs';",
        'other.cjs': "require('./required.mjs');",
      });
      try {
        const [output] = await buildAndRunEntries(dir, ['main.mjs'], layout, args);
        const once = 'called\n2 2 true call,count,default';
        expect(output.trim()).toBe(`${once}\n${once}`);
      } finally {
        await cleanup();
      }
    });
}
