import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { readdirSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// What a file passes on from a module that is not in the bundle: in every kind of output the names
// have to be there, and stay apart from variables with the same name.
describe('names that a file passes on from an external module', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  beforeAll(async () => {
    fixture = await createFixture({
      'package.json': '{}',
      'node_modules/ext/package.json': '{ "type": "module", "main": "index.js" }',
      'node_modules/ext/index.js': `export const use = () => 'used'; export const other = 'other';
        export default 'default'; const dash = 'dash'; export { dash as 'a-b' }; const f = 'fn'; export { f as delete };`,
      'node_modules/ext2/package.json': '{ "type": "module", "main": "index.js" }',
      'node_modules/ext2/index.js': "export const other = 'other2';",
      'own.js':
        "const use = 'mine', other = 3, use_1 = 5; export const read = () => use + other + use_1;",
      'by-name.js': "export { use, use as again } from 'ext'; export const own = 'own';",
      'renamed.js':
        "export { default as named, other as default, 'a-b' as dash, delete } from 'ext'; export { other as 'c-d' } from 'ext2';",
      'two.js': "export { other } from 'ext'; export { other as other2 } from 'ext2';",
      'namespace.js': "export * as all from 'ext'; export * as 'b-c' from 'ext2';",
      'written-out.js':
        "import { use } from 'ext'; import * as all from 'ext2'; export { use, all };",
      'barrel.js':
        "export * from './by-name.js'; export * from './two.js'; export { default, dash } from './renamed.js';",
    });
  });
  afterAll(() => fixture.cleanup());

  const cases: Record<string, [code: string, shown: string]> = {
    'an import': [
      `import { read } from './own.js'; import { use, again, own } from './by-name.js'; console.log(use(), again(), own, read());`,
      'used used own mine35',
    ],
    'default and names that are no variables': [
      `import value, { named, dash, delete as remove, 'c-d' as cd } from './renamed.js'; console.log(value, named !== undefined, dash, remove, cd);`,
      'other true dash fn other2',
    ],
    'the same name of two modules': [
      "import { other, other2 } from './two.js'; console.log(other, other2);",
      'other other2',
    ],
    'the whole module': [
      `import { all, 'b-c' as two } from './namespace.js'; import { use, all as all2 } from './written-out.js';
        console.log(all.use(), two.other, use(), all2.other);`,
      'used other2 used other2',
    ],
    'a file in between': [
      "import value, { use, own, other2, dash } from './barrel.js'; console.log(value, use(), own, other2, dash);",
      'other used own other2 dash',
    ],
    'the namespace of the file': [
      "import * as all from './barrel.js'; console.log(all.use(), all.default, Object.keys(all).sort().join());",
      'used other again,dash,default,other,other2,own,use',
    ],
    'import()': [
      "import('./barrel.js').then((all) => console.log(all.use(), all.other2, all.dash));",
      'used other2 dash',
    ],
    'require()': [
      "const all = require('./barrel.js'); console.log(all.use(), all.other2, all.dash);",
      'used other2 dash',
    ],
  };
  const forms = [
    ['--format=esm'],
    ['--format=cjs'],
    ['--format=esm', '--minify'],
    ['--format=cjs', '--minify'],
    ['--format=esm', '--splitting'],
    ['--format=cjs', '--splitting'],
    ['--format=esm', '--preserve-modules'],
    ['--format=cjs', '--preserve-modules'],
    ['--format=esm', '--target=es5'],
  ];

  const build = async (name: string, code: string, form: string[]) => {
    const out = join(fixture.dir, `out-${form.join('')}-${name}`.replaceAll(/[^\w/\\:.-]/g, '-'));
    const entry = join(fixture.dir, `${name.replaceAll(/\W/g, '-')}.js`);
    await Bun.write(entry, code);
    const args = ['--external', 'ext', '--external', 'ext2', '--platform=node', '--outdir', out];
    const built = await runZntc(['--bundle', entry, ...form, ...args]);
    expect(built.exitCode, `${form.join(' ')}: ${built.stderr}`).toBe(0);
    await Bun.write(
      join(out, 'package.json'),
      form[0] === '--format=esm' ? '{ "type": "module" }' : '{}',
    );
    const files = readdirSync(out);
    const main = files.find(
      (file) => file === 'bundle.js' || file === `${name.replaceAll(/\W/g, '-')}.js`,
    )!;
    return join(out, main);
  };

  test.each(Object.keys(cases))('%s', async (name) => {
    const [code, shown] = cases[name];
    for (const form of forms) {
      const main = await build(name, code, form);
      expect((await runNode(main)).stdout, form.join(' ')).toBe(shown);
    }
  });

  test('the exports of an entry', async () => {
    const code = `import { read } from './own.js'; export { use, default as named, other as default, 'a-b' as dash, 'a-b' } from 'ext';
      export * as all from 'ext2'; export { own, other2 } from './barrel.js'; read();`;
    for (const form of forms) {
      const main = await build('entry', code, form);
      const show = join(main, '../show.mjs');
      const load = form[0] === '--format=esm' ? 'await import' : 'createRequire(import.meta.url)';
      await Bun.write(
        show,
        `import { createRequire } from 'node:module'; const all = ${load}(${JSON.stringify(main)});
        console.log(all.use(), all.named !== undefined, all.default, all.dash, all['a-b'], all.all.other, all.own, all.other2);`,
      );
      expect((await runNode(show)).stdout, form.join(' ')).toBe(
        'used true other dash dash other2 own other2',
      );
    }
  });
});
