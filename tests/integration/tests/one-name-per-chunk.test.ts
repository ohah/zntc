import { afterEach, describe, expect, test } from 'bun:test';
import { buildAndRunEntries, createFixture, OUTPUT_LAYOUTS } from './helpers';

// All files of a chunk share one scope, so a short name may stand for one thing only. Some
// files are written with declarations that nothing needs, for example an entry without
// `--minify-syntax`. The names of these stayed as they were, and the mangler gave them away
// again: "Identifier 'ka' has already been declared".
const LETTERS = [...'abcdefghijklmnopqrstuvwxyz'];
const TWO_LETTERS = LETTERS.flatMap((a) => LETTERS.map((b) => a + b)).filter(
  (name) => !['as', 'do', 'if', 'in', 'is', 'of'].includes(name),
);
const UNNEEDED = TWO_LETTERS.map((name) => `class ${name} { wrong() {} }`).join('\n');
const PACKAGE = '{"type":"module","sideEffects":false,"main":"index.js"}';

function files(modules: number, names: number): Record<string, string> {
  const result: Record<string, string> = {
    'package.json': '{"type":"module"}',
    'node_modules/whole/package.json': PACKAGE,
    'node_modules/whole/index.js': `${UNNEEDED}
const all = [${TWO_LETTERS.join()}];
function needed() { return 'needed'; }
export { all, needed };`,
    'node_modules/passes-on/package.json': PACKAGE,
    'node_modules/passes-on/index.js': "export * from 'whole';",
    'lazy.js': "export const lazy = 'later';",
  };
  const index = ["import { needed } from 'passes-on';"];
  for (let m = 0; m < modules; m++) {
    result[`old${m}.cjs`] = `exports.old = () => ${m};`;
    const own = Array.from({ length: names }, (_, n) => `value_${m}_${n}`);
    result[`m${m}.js`] = `import { old } from './old${m}.cjs';
${own.map((name, n) => `const ${name} = () => ${n};`).join('\n')}
export const sum${m} = () => old() + [${own.join()}].reduce((sum, value) => sum + value(), 0);`;
    index.push(`import { sum${m} } from './m${m}.js';`);
  }
  index.push(
    `console.log(needed(), ${Array.from({ length: modules }, (_, m) => `sum${m}()`).join(' + ')});`,
    "import('./lazy.js').then((m) => console.log(m.lazy));",
  );
  result['index.js'] = index.join('\n');
  return result;
}

describe('names of one chunk', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  // There are 54 names with one letter and 54 * 64 with two.
  for (const [modules, names] of [
    [2, 10],
    [4, 30],
    [4, 900],
  ]) {
    for (const layout of names < 900
      ? OUTPUT_LAYOUTS
      : OUTPUT_LAYOUTS.filter(([l, f]) => l !== 'preserve-modules' && f === 'esm')) {
      test(`${modules * names} names, ${layout.join(' ')}`, async () => {
        const created = await createFixture(files(modules, names));
        cleanup = created.cleanup;
        const [index] = await buildAndRunEntries(created.dir, ['index.js'], layout, ['--minify']);
        const sum = (modules * names * (names - 1)) / 2 + (modules * (modules - 1)) / 2;
        expect(index.trim()).toBe(`needed ${sum}\nlater`);
      });
    }
  }

  for (const layout of OUTPUT_LAYOUTS) {
    test(`an entry with unneeded names, ${layout.join(' ')}`, async () => {
      const own = files(4, 30);
      own['index.js'] += `\n${UNNEEDED}`;
      const created = await createFixture(own);
      cleanup = created.cleanup;
      const args = ['--minify-identifiers'];
      const [index] = await buildAndRunEntries(created.dir, ['index.js'], layout, args);
      expect(index.trim()).toBe('needed 1746\nlater');
    });
  }
});
