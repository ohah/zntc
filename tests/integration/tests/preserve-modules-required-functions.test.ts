import { afterEach, describe, expect, test } from 'bun:test';
import { mkdirSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { buildAndRunEntries, createFixture, runNode, undeclaredNames } from './helpers';

// A CommonJS file loads an ES module with `require()`. Functions of the module that are not simple
// become variables then, so that they keep their strict mode.
const FORMS: Record<string, [declaration: string, call: string]> = {
  plain: ['function f(a) { return a; }', 'f(1)'],
  default: ['function f(a = 1) { return a; }', 'f()'],
  rest: ['function f(...a) { return a.length; }', 'f(1, 2)'],
  pattern: ['function f({ a }, [b]) { return a + b; }', 'f({ a: 1 }, [2])'],
  async: ['async function f(a = 1) { return a; }', 'typeof f().then'],
  generator: ['function* f(a = 1) { yield a; }', '[...f()].length'],
  class: ['class f { constructor(a = 1) { this.a = a; } }', 'new f().a'],
};
// How the function gets from its file to the one that calls it.
const WAYS: Record<string, (declaration: string) => [first: string, second: string, read: string]> =
  {
    named: (text) => [
      `export ${text}`,
      "export { f } from './first.js';",
      "import { f } from './second.js';",
    ],
    star: (text) => [
      `export ${text}`,
      "export * from './first.js';",
      "import { f } from './second.js';",
    ],
    direct: (text) => [`export ${text}`, '', "import { f } from './first.js';"],
    renamed: (text) => [`${text} export { f as g };`, '', "import { g as f } from './first.js';"],
    default: (text) => [`export default ${text}`, '', "import f from './first.js';"],
    anonymous: (text) => [
      `export default ${text.replace(/ f\b/, ' ')}`,
      '',
      "import f from './first.js';",
    ],
    namespace: (text) => [
      `export ${text}`,
      '',
      "import * as all from './first.js'; const f = all.f;",
    ],
  };

const files: Record<string, string> = {
  'node_modules/p/package.json': '{"name":"p","type":"module","main":"index.js"}',
};
const names: string[] = [];
for (const [form, [declaration, call]] of Object.entries(FORMS))
  for (const [way, make] of Object.entries(WAYS)) {
    if (form !== 'default' && way !== 'named' && way !== 'default') continue;
    const [first, second, read] = make(declaration);
    const name = `${way}_${form}`;
    names.push(name);
    files[`node_modules/p/${name}/first.js`] = first;
    if (second) files[`node_modules/p/${name}/second.js`] = second;
    files[`node_modules/p/${name}/call.js`] =
      `${read} export const ${name} = ${call} + ' ' + f.name;`;
  }
files['node_modules/p/index.js'] = names
  .map((name) => `export { ${name} } from './${name}/call.js';`)
  .join('\n');
files['package.cjs'] = "console.log(JSON.stringify(require('p'), null, 1));";
files['file.cjs'] = names
  .map(
    (name) =>
      `console.log(Object.keys(require('p/${name}/first.js')).filter((key) => key !== '__esModule').join());`,
  )
  .concat(names.map((name) => `console.log(require('p/${name}/call.js').${name});`))
  .join('\n');
files['import.cjs'] =
  "import('p').then((all) => { for (const name of Object.keys(require('p'))) console.log(name, all[name]); });";

describe('--preserve-modules --format=cjs', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  for (const entry of ['package.cjs', 'file.cjs', 'import.cjs'])
    for (const args of [[], ['--minify'], ['--target=es5']])
      test(`functions of an ES module behind ${entry} ${args.join('')}`, async () => {
        const created = await createFixture(files);
        cleanup = created.cleanup;
        const [printed] = await buildAndRunEntries(
          created.dir,
          [entry],
          ['preserve-modules', 'cjs'],
          [...args, '--keep-names'],
        );
        expect(printed).toBe((await runNode(join(created.dir, entry))).stdout);
      });

  // A file whose exports nobody uses is left out. The file that passes them on has getters for them.
  test('names of a file that is left out can be read', async () => {
    const created = await createFixture({
      'node_modules/p/package.json':
        '{"name":"p","type":"module","main":"index.js","sideEffects":false}',
      'node_modules/p/index.js':
        "import { d } from './b.js'; export { a } from './a.js'; export { b, default as c } from './b.js'; export * from './star.js'; export * as e from './star.js'; export { d };",
      'node_modules/p/a.js': "export const a = 'a';",
      'node_modules/p/b.js': "export const b = 'b', d = 'd'; export default 'c';",
      'node_modules/p/star.js': "export const star = 'star';",
      'entry.js': "import { a } from 'p'; console.log(a);",
    });
    cleanup = created.cleanup;
    const layout = ['preserve-modules', 'cjs'] as const;
    const [printed] = await buildAndRunEntries(created.dir, ['entry.js'], [...layout]);
    expect(printed).toBe('a');
    expect(await undeclaredNames(created.dir)).toEqual([]);
  });
});
