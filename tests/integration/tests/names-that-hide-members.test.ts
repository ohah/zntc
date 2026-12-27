import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntcInDir } from './helpers';

// `space.named()` becomes a call of the variable behind the name. The source did not have to keep
// that variable's name free, so a parameter or a local variable around the call can have the same one.
describe('a local name does not hide a member of a namespace', () => {
  const two = 'const w = () => "right"; export { w as named };';
  const programs: Record<string, Record<string, string>> = {
    'a parameter': {
      'lib.js': `import * as space from './two.js'; export const read = (w = 'own') => w + space.named();`,
    },
    'a parameter with the name of the member': {
      'two.js': "export const named = () => 'right'; export const spare = () => 'spare';",
      'lib.js': `import * as space from './two.js'; export const read = (named = 'own') => named + space.named();`,
    },
    'a variable of a block': {
      'lib.js': `import * as space from './two.js'; export const read = () => { for (const w of ['own']) return w + space.named(); };`,
    },
    'a function inside of a function': {
      'lib.js': `import * as space from './two.js'; export const read = () => { function w() { return 'own'; } return w() + space.named(); };`,
    },
    'a file between': {
      'between.js': "export * from './two.js';",
      'lib.js': `import * as space from './between.js'; export const read = (w = 'own') => w + space.named();`,
    },
    'a namespace that a file exports': {
      'between.js': "import * as space from './two.js'; export { space };",
      'lib.js': `import { space } from './between.js'; export const read = (w = 'own') => w + space.named();`,
    },
    'a namespace that a file exports as its default': {
      'two.js': "export const named = () => 'right'; export const spare = () => 'spare';",
      'between.js': "import * as space from './two.js'; export default space;",
      'lib.js': `import space from './between.js'; export const read = (named = 'own') => named + space.named();`,
    },
    'a namespace inside of a namespace': {
      'between.js': "export * as inner from './two.js';",
      'lib.js': `import * as all from './between.js'; export const read = (w = 'own') => w + all.inner.named();`,
    },
    'a namespace that is used as a value, too': {
      'lib.js': `import * as space from './two.js'; globalThis.kept = space; export const read = (w = 'own') => w + space.named();`,
    },
    'a function that evaluates code': {
      'lib.js': `import * as space from './two.js'; export const read = (w = 'own') => (0, eval)('1') && eval('w') + space.named();`,
    },
  };
  const forms = [
    [],
    ['--target=es5'],
    ['--splitting'],
    ['--splitting', '--format=cjs'],
    ['--splitting', '--target=es5'],
    ['--preserve-modules'],
  ];
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  beforeAll(async () => {
    const files: Record<string, string> = { 'package.json': '{ "type": "module" }' };
    Object.values(programs).forEach((program, index) => {
      const all = {
        'two.js': two,
        ...program,
        'a.js': "import * as all from './lib.js'; console.log(all.read());",
        'b.js':
          "import { read } from './lib.js'; import('./a.js').then(() => console.log(read()));",
      };
      for (const [file, text] of Object.entries(all)) files[`${index}/${file}`] = text;
    });
    fixture = await createFixture(files);
  });
  afterAll(() => fixture.cleanup());

  test.each(Object.keys(programs))('%s', async (title) => {
    const folder = join(fixture.dir, String(Object.keys(programs).indexOf(title)));
    for (const form of forms) {
      const out = join(folder, 'out' + form.join(''));
      const one = form.length === 0 || form[0].startsWith('--target');
      const built = await runZntcInDir(folder, [
        '--bundle',
        ...(one ? ['b.js', '-o', join(out, 'b.js')] : ['a.js', 'b.js', '--outdir', out]),
        ...form,
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      const type = form.includes('--format=cjs') ? 'commonjs' : 'module';
      await Bun.write(join(out, 'package.json'), `{ "type": "${type}" }`);
      const { stdout } = await runNode(join(out, 'b.js'));
      expect(stdout.split('\n'), form.join(' ')).toEqual(['ownright', 'ownright']);
      // The object of the namespace is only there for those who use it as a value.
      if (form.length === 0 && !/used as a value|evaluates code/.test(title))
        expect(await Bun.file(join(out, 'b.js')).text()).not.toContain('get named');
    }
  });

  test('a minified parameter can reuse the name of a replaced namespace import', async () => {
    // The parameter gets the name t. The output reads the function behind t.x1 directly.
    // In safety builds the linker mistook t for an actual read and aborted the build.
    const one = await createFixture({
      'package.json': '{ "type": "module" }',
      'a.js': 'export const x1 = () => 1;',
      'b.js': "export * as ns from './a.js';",
      'entry.js': `import { ns as t } from './b.js';
        export const read = (value) => value + t.x1();
        console.log(read(4));`,
    });
    try {
      const out = join(one.dir, 'out.js');
      const built = await runZntcInDir(one.dir, ['--bundle', 'entry.js', '--minify', '-o', out]);
      expect(built.exitCode, built.stderr).toBe(0);
      expect((await runNode(out)).stdout).toBe('5');
    } finally {
      await one.cleanup();
    }
  });

  test('a member of a namespace that another file exports, in one file', async () => {
    const imports = [
      "import { z } from './named.js'",
      "import z from './named.js'",
      "import z from './default.js'",
      "import { again as z } from './far.js'",
    ];
    const files = {
      'package.json': '{ "type": "module" }',
      'two.js': two,
      'named.js': "import * as z from './two.js'; export { z, z as default };",
      'default.js': "import * as z from './two.js'; export default z;",
      'far.js': "export { z as again } from './named.js';",
      ...Object.fromEntries(
        imports.map((code, i) => [
          `main${i}.js`,
          `${code}; const read = (w) => w + z.named(); console.log(read('own'));`,
        ]),
      ),
    };
    const one = await createFixture(files);
    try {
      for (const [i, code] of imports.entries()) {
        for (const form of [[], ['--minify'], ['--target=es5']]) {
          const out = join(one.dir, 'out.js');
          const built = await runZntcInDir(one.dir, [
            '--bundle',
            `main${i}.js`,
            '-o',
            out,
            ...form,
          ]);
          expect(built.exitCode, built.stderr).toBe(0);
          expect((await runNode(out)).stdout, [code, ...form].join(' ')).toBe('ownright');
        }
      }
    } finally {
      await one.cleanup();
    }
  });
});
