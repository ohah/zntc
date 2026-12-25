import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// `import value from 'pkg'` reads `default` of a package that was an ES module before it became
// CommonJS (`__esModule`), and any other package as a whole.
describe('the default of an external package in CommonJS output', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  beforeAll(async () => {
    const main = '{ "main": "index.js" }';
    fixture = await createFixture({
      'package.json': '{}',
      'node_modules/marked/package.json': main,
      'node_modules/marked/index.js':
        "exports.__esModule = true; exports.default = () => 'marked'; exports.name = 'named';",
      'node_modules/plain/package.json': main,
      'node_modules/plain/index.js':
        "module.exports = () => 'plain'; module.exports.more = 'member';",
      'node_modules/written-as-module/package.json': '{ "type": "module", "main": "index.js" }',
      'node_modules/written-as-module/index.js':
        "export default () => 'module'; export const name = 'named';",
      'passes-on.js':
        "export { default, default as marked, name } from 'marked'; export { default as plain } from 'plain';",
    });
  });
  afterAll(() => fixture.cleanup());

  const cases: Record<string, [code: string, shown: string]> = {
    default: [
      "import marked, { name } from 'marked'; import plain from 'plain'; import value from 'written-as-module'; console.log(marked(), name, plain(), value());",
      'marked named plain module',
    ],
    'default by name': [
      "import { default as marked } from 'marked'; import { 'default' as plain } from 'plain'; console.log(marked(), plain());",
      'marked plain',
    ],
    'a namespace': [
      "import * as marked from 'marked'; import * as plain from 'plain'; const all = [marked, plain]; console.log(marked.default(), plain.default(), plain.more, all.map((one) => typeof one.default).join());",
      'marked plain member function,function',
    ],
    'a module of Node': [
      "import path, { sep } from 'node:path'; import * as url from 'url'; console.log(path.sep === sep, typeof url.parse);",
      'true function',
    ],
    'through another file': [
      "import value, { marked, name, plain } from './passes-on.js'; import * as all from './passes-on.js'; console.log(value(), marked(), name, plain(), all.default(), all.plain());",
      'marked marked named plain marked plain',
    ],
    'members of a namespace': [
      "import * as all from './passes-on.js'; console.log(all.default(), all.marked(), all.plain());",
      'marked marked plain',
    ],
    'in a file that require() loads': [
      "const all = require('./passes-on.js'); console.log(all.default(), all.marked(), all.name, all.plain());",
      'marked marked named plain',
    ],
  };
  const forms = [[], ['--minify'], ['--splitting'], ['--preserve-modules'], ['--target=es5']];
  const build = async (name: string, form: string[]) => {
    const split = form[0] === '--splitting' || form[0] === '--preserve-modules';
    const out = join(fixture.dir, `out${form.join('')}`);
    const file = join(out, `${name}.js`);
    const externals = ['marked', 'plain', 'written-as-module'].flatMap((one) => [
      '--external',
      one,
    ]);
    const built = await runZntc([
      '--bundle',
      join(fixture.dir, `${name}.js`),
      '--format=cjs',
      '--platform=node',
      ...externals,
      ...form,
      ...(split ? ['--outdir', out] : ['-o', file]),
    ]);
    expect(built.exitCode, built.stderr).toBe(0);
    return file;
  };

  test.each(Object.keys(cases))('%s', async (title) => {
    const name = title.replaceAll(/\W/g, '-');
    await Bun.write(join(fixture.dir, `${name}.js`), cases[title][0]);
    for (const form of forms) {
      expect((await runNode(await build(name, form))).stdout, form.join()).toBe(cases[title][1]);
    }
  });

  test('exported by an entry', async () => {
    for (const form of forms) {
      const file = await build('passes-on', form);
      const show = join(fixture.dir, `show${form.join('')}.cjs`);
      await Bun.write(
        show,
        `const all = require(${JSON.stringify(file)}); console.log(all.default(), all.marked(), all.name, all.plain());`,
      );
      expect((await runNode(show)).stdout, form.join()).toBe('marked marked named plain');
    }
  });
});
