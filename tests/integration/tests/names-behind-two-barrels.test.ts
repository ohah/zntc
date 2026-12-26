import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { existsSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runNode, runZntcInDir } from './helpers';

// The names of an external package and of a CommonJS file are only known when the program runs. A file
// that has them through `export * from './other'` passes them on as well.
describe('names that come through several files', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  beforeAll(async () => {
    fixture = await createFixture({
      'package.json': '{}',
      'zntc.config.json': '{ "entryErrorGuard": false }',
      'node_modules/pkg/package.json': '{ "main": "index.js" }',
      'node_modules/pkg/index.js': "exports.outside = 'outside';",
      'old.cjs': "exports.old = 'old';",
      'has-old.js': "export * from './old.cjs'; export const own = 'own';",
      'has-pkg.js': "export * from 'pkg'; export const own = 'own';",
      'inner.js': "export * as inner from './has-old.js'; export const last = 'last';",
      'behind-old.js': "export * from './has-old.js'; export const last = 'last';",
      'behind-pkg.js': "export * from './has-pkg.js'; export const last = 'last';",
    });
  });
  afterAll(() => fixture.cleanup());

  const keys =
    "Object.keys(all).filter((key) => key !== 'default' && key !== 'module.exports').sort().join()";
  const programs: Record<string, [code: string, shown: string]> = {
    'the object of a CommonJS name': [
      `import * as all from './behind-old.js'; const list = [all]; console.log(list[0].old, all.own, ${keys});`,
      'old own last,old,own',
    ],
    'a member of a CommonJS file': [
      "import * as all from './behind-old.js'; console.log(all.old, all.own, all.last);",
      'old own last',
    ],
    'the object of an external name': [
      `import * as all from './behind-pkg.js'; const list = [all]; console.log(list[0].outside, all.own, ${keys});`,
      'outside own last,outside,own',
    ],
    'a member of an external package': [
      "import * as all from './behind-pkg.js'; console.log(all.outside, all.own, all.last);",
      'outside own last',
    ],
    'a namespace that nobody reads': [
      "import * as all from './inner.js'; console.log(all.last);",
      'last',
    ],
    'only one file between': [
      `import * as all from './has-old.js'; import * as other from './has-pkg.js'; const list = [all, other]; console.log(list[0].old, list[1].outside, ${keys});`,
      'old outside old,own',
    ],
  };
  const react = '--platform=react-native';
  const forms = [
    ['--format=esm'],
    ['--format=cjs'],
    ['--format=esm', '--splitting'],
    ['--format=cjs', '--splitting'],
    ['--format=esm', '--preserve-modules'],
    ['--format=cjs', '--preserve-modules'],
    ['--format=cjs', '--minify'],
    ['--format=esm', '--dev'],
    ['--format=cjs', react],
    ['--format=esm', '--preserve-modules', react],
    ['--format=cjs', '--preserve-modules', react],
  ];
  const build = async (name: string, form: string[]) => {
    const out = join(fixture.dir, 'out', name + form.join(''));
    const built = await runZntcInDir(fixture.dir, [
      '--bundle',
      join(fixture.dir, `${name}.js`),
      '--platform=node',
      '--external',
      'pkg',
      ...form,
      '--outdir',
      out,
    ]);
    expect(built.exitCode, built.stderr).toBe(0);
    const type = form[0] === '--format=esm' ? 'module' : 'commonjs';
    await Bun.write(join(out, 'package.json'), `{ "type": "${type}" }`);
    const file = join(out, `${name}.js`);
    return { out, file: existsSync(file) ? file : join(out, 'bundle.js') };
  };

  test.each(Object.keys(programs))('%s', async (title) => {
    const name = title.replaceAll(' ', '-');
    await Bun.write(join(fixture.dir, `${name}.js`), programs[title][0]);
    for (const form of forms) {
      const { file } = await build(name, form);
      expect((await runNode(file)).stdout, form.join(' ')).toBe(programs[title][1]);
    }
  });

  test('an object in a chunk of its own', async () => {
    await Bun.write(
      join(fixture.dir, 'later.js'),
      "import * as all from './behind-old.js'; const list = [all]; export const go = () => list[0].old + all.last;",
    );
    await Bun.write(
      join(fixture.dir, 'first.js'),
      "import * as all from './behind-old.js'; const list = [all]; import('./later.js').then((later) => console.log(list[0].old, later.go()));",
    );
    for (const form of forms.filter((one) => one.includes('--splitting') && !one.includes(react))) {
      const { file } = await build('first', form);
      expect((await runNode(file)).stdout, form.join(' ')).toBe('old oldlast');
    }
  });
});
