import { describe, expect, test } from 'bun:test';
import { mkdirSync, readdirSync, readFileSync, symlinkSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { createFixture, runNode, runZntcInDir } from './helpers';

// A file that is a symbolic link belongs to where it really is, as in Node: its imports begin there,
// and it is one module however many links lead to it.
const FILES = {
  'package.json': '{"type":"module"}',
  'src/near.js': "export const near = 'NEAR_THE_LINK';",
  'real/near.js': "export const near = 'NEAR_THE_FILE';",
  'real/real.js':
    "import { near } from './near.js'; globalThis.runs = (globalThis.runs ?? 0) + 1; export const real = near + globalThis.runs;",
  'real/typed.ts':
    "import { near } from './near.js'; export const typed: string = 'TYPED_' + near;",
  'real/node_modules/dep/package.json': '{"name":"dep","main":"index.js"}',
  'real/node_modules/dep/index.js': "module.exports = 'DEP_OF_THE_FILE';",
  'real/uses.cjs': "module.exports = require('dep');",
};
const LINKS = {
  'src/link.js': '../real/real.js',
  'src/again.js': './link.js',
  'src/typed.ts': '../real/typed.ts',
  'src/uses.cjs': '../real/uses.cjs',
  'src/folder': '../real',
};
const MAIN = `import { real } from './link.js'; import { real as again } from './again.js';
import { real as inFolder } from './folder/real.js'; import { typed } from './typed'; import uses from './uses.cjs';
console.log([real, again, inFolder, typed, uses].join(' '));`;

async function withApp(
  files: Record<string, string>,
  links: Record<string, string>,
  check: (dir: string) => Promise<void>,
) {
  const { dir, cleanup } = await createFixture({ ...FILES, ...files });
  try {
    for (const [name, target] of Object.entries(links)) {
      mkdirSync(dirname(join(dir, name)), { recursive: true });
      symlinkSync(target, join(dir, name));
    }
    await check(dir);
  } finally {
    await cleanup();
  }
}

describe.skipIf(process.platform === 'win32')('source files that are symbolic links', () => {
  for (const flags of [
    [],
    ['--minify'],
    ['--splitting', '--outdir', 'out'],
    ['--preserve-modules', '--outdir', 'out'],
  ]) {
    test(`a bundle does what Node does: ${flags.join(' ') || 'one file'}`, () =>
      withApp({ 'src/main.js': MAIN }, LINKS, async (dir) => {
        const out = flags.includes('--outdir') ? [] : ['-o', 'out/main.js'];
        const built = await runZntcInDir(dir, [
          '--bundle',
          'src/main.js',
          '--format=esm',
          ...flags,
          ...out,
        ]);
        expect(built.exitCode, built.stderr).toBe(0);
        const names = readdirSync(join(dir, 'out'), { recursive: true }) as string[];
        const main = names.find((name) => name.endsWith('main.js'))!;
        const ran = await runNode(join(dir, 'out', main));
        expect(ran.stdout.trim(), ran.stderr).toBe(
          'NEAR_THE_FILE1 NEAR_THE_FILE1 NEAR_THE_FILE1 TYPED_NEAR_THE_FILE DEP_OF_THE_FILE',
        );
      }));
  }

  test('with --preserve-symlinks a file stays where the link is', () =>
    withApp(
      { 'src/main.js': "import { real } from './link.js'; console.log(real);" },
      { 'src/link.js': '../real/real.js' },
      async (dir) => {
        const args = ['--bundle', 'src/main.js', '--preserve-symlinks', '-o', 'out.js'];
        const built = await runZntcInDir(dir, args);
        expect(built.exitCode, built.stderr).toBe(0);
        const code = readFileSync(join(dir, 'out.js'), 'utf8');
        expect(code).toContain('NEAR_THE_LINK');
        expect(code).not.toContain('NEAR_THE_FILE');
      },
    ));

  test('a link that leads nowhere is an error with its name', () =>
    withApp(
      { 'src/main.js': "import './gone.js';" },
      { 'src/gone.js': '../real/gone.js' },
      async (dir) => {
        const built = await runZntcInDir(dir, ['--bundle', 'src/main.js', '-o', 'out.js']);
        expect(built.exitCode).not.toBe(0);
        expect(built.stderr).toContain('gone.js');
      },
    ));

  // Styles that have to be compiled first make the npm package build from a copy of the sources.
  for (const [name, bin, styles] of [
    ['the native command line', 'zig', {}],
    ['the npm package', 'js', {}],
    ['a copy of the sources', 'js', { 'src/look.module.css': '.look{color:green}' }],
  ] as const) {
    test(`a page with links to scripts and styles: ${name}`, () =>
      withApp(
        {
          ...styles,
          'index.html': '<div></div><script type="module" src="/src/main.js"></script>',
          'src/main.js':
            "import { real } from './link.js'; import './link.css'; import uses from './uses.cjs'; import kit from './kit/index.js'; console.log(real, uses, kit);",
          'src/kit/index.js': "export { default } from 'inner';",
          'src/kit/node_modules/inner/package.json': '{"name":"inner"}',
          'src/kit/node_modules/inner/index.js': "module.exports = 'PACKAGE_OF_A_FOLDER';",
          'real/real.css': "@import './near.css'; .real{color:red}",
          'real/near.css': '.near{color:blue}',
        },
        {
          'src/link.js': '../real/real.js',
          'src/link.css': '../real/real.css',
          'src/uses.cjs': '../real/uses.cjs',
        },
        async (dir) => {
          const built = await runZntcInDir(dir, ['build', '.'], { bin });
          expect(built.exitCode, built.stderr).toBe(0);
          const texts = (readdirSync(join(dir, 'dist')) as string[])
            .filter((file) => /\.(js|css)$/.test(file))
            .map((file) => readFileSync(join(dir, 'dist', file), 'utf8'))
            .join('\n');
          for (const text of [
            'NEAR_THE_FILE',
            'DEP_OF_THE_FILE',
            'PACKAGE_OF_A_FOLDER',
            '.near',
            '.real',
          ])
            expect(texts).toContain(text);
          expect(texts).not.toContain('NEAR_THE_LINK');
        },
      ));
  }
});
