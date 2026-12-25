import { afterEach, describe, expect, test } from 'bun:test';
import {
  existsSync,
  mkdirSync,
  readFileSync,
  readdirSync,
  realpathSync,
  symlinkSync,
  writeFileSync,
} from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { createFixture, runNode, runZntcInDir } from './helpers';

// root 가 없거나 root 밖이면 파일 이름만 남아, 폴더마다 있는 index.js 가 서로 부딪쳐 빌드가 멈췄다.
const components = {
  'app/src/index.js': "export * from './button/index.js'; export * from './input/index.js';",
  'app/src/button/index.js': "export const button = 'b';",
  'app/src/input/index.js':
    "import { button } from '../button/index.js'; import data from './data.json'; export const input = button + data.k;",
  'app/src/input/data.json': '{"k":1}',
};
type Project = {
  files: Record<string, string>;
  link?: [string, string];
  entries?: string[];
  /** 원본의 폴더에서 시작하는 이름 전부와, `--preserve-modules-root=src` 일 때의 이름 전부. */
  names: string[];
  rooted: string[];
  prints: string;
};
const projects: Record<string, Project> = {
  'files below one folder': {
    files: components,
    names: ['button/index.js', 'index.js', 'input/data.json.js', 'input/index.js'],
    rooted: ['button/index.js', 'index.js', 'input/data.json.js', 'input/index.js'],
    prints: 'button b input b1',
  },
  'a dependency': {
    files: {
      'app/src/index.js': "export { default as dep } from 'dep'; export * from './own/index.js';",
      'app/src/own/index.js': 'export const own = 1;',
      'app/node_modules/dep/package.json': '{"name":"dep","main":"index.js"}',
      'app/node_modules/dep/index.js':
        "export { v as default } from './lib/index.js'; export const own = 2;",
      'app/node_modules/dep/lib/index.js': 'export const v = 3;',
    },
    names: [
      'node_modules/dep/index.js',
      'node_modules/dep/lib/index.js',
      'src/index.js',
      'src/own/index.js',
    ],
    rooted: [
      'index.js',
      'node_modules/dep/index.js',
      'node_modules/dep/lib/index.js',
      'own/index.js',
    ],
    prints: 'dep 3 own 1',
  },
  'files next to the project and a linked package': {
    files: {
      'app/src/index.js': "export * from '../../other/src/index.js'; export * from 'linked';",
      'other/src/index.js': "export const other = 'o';",
      'linked/package.json': '{"name":"linked","main":"src/index.js"}',
      'linked/src/index.js': "export const linked = 'l';",
    },
    link: ['app/node_modules/linked', '../../linked'],
    names: ['app/src/index.js', 'linked/src/index.js', 'other/src/index.js'],
    rooted: ['index.js', 'linked/src/index.js', 'other/src/index.js'],
    prints: 'linked l other o',
  },
  'several entries and a folder with a similar name': {
    files: {
      'app/src/a/index.js': "export { x } from '../../src2/index.js';",
      'app/src/b/index.js': "export { x as y } from '../../src2/index.js';",
      'app/src2/index.js': 'export const x = 5;',
    },
    entries: ['src/a/index.js', 'src/b/index.js'],
    names: ['src/a/index.js', 'src/b/index.js', 'src2/index.js'],
    rooted: ['a/index.js', 'b/index.js', 'src2/index.js'],
    prints: 'x 5',
  },
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});
async function project({ files, link }: Pick<Project, 'files' | 'link'>) {
  const fixture = await createFixture({ 'app/package.json': '{"type":"module"}', ...files });
  cleanup = fixture.cleanup;
  if (link) {
    mkdirSync(dirname(join(fixture.dir, link[0])), { recursive: true });
    symlinkSync(link[1], join(fixture.dir, link[0]));
  }
  return join(realpathSync(fixture.dir), 'app');
}
const scripts = (dir: string) =>
  readdirSync(dir, { recursive: true, encoding: 'utf8' })
    .map((name) => name.replaceAll('\\', '/'))
    .filter((name) => name.endsWith('.js'))
    .sort();
const show =
  'console.log(Object.entries(m).filter(([k]) => k !== "default" && k !== "module.exports").sort().flat().join(" "));';

describe('--preserve-modules keeps the folders of the source', () => {
  for (const [
    name,
    { files, link, entries = ['src/index.js'], names, rooted, prints },
  ] of Object.entries(projects)) {
    for (const format of ['esm', 'cjs']) {
      test(`${name}: ${format}`, async () => {
        const app = await project({ files, link });
        for (const args of [[], ['--minify'], ['--target=es5']]) {
          for (const [root, expected] of [
            [[], names],
            [['--preserve-modules-root=src'], rooted],
          ]) {
            const out = `out-${args.length}${args[0] ?? ''}-${root.length}`;
            const built = await runZntcInDir(app, [
              '--bundle',
              ...entries,
              `--format=${format}`,
              '--platform=node',
              '--preserve-modules',
              '--outdir',
              out,
              ...root,
              ...args,
            ]);
            expect(built.exitCode, built.stderr).toBe(0);
            expect(scripts(join(app, out)).filter((file) => !file.startsWith('runtime-'))).toEqual(
              expected,
            );
            const type = format === 'esm' ? 'module' : 'commonjs';
            writeFileSync(join(app, out, 'package.json'), JSON.stringify({ type }));
            const entry = root.length
              ? entries[0]!.replace('src/', '')
              : expected.find((file) => entries[0]!.endsWith(file) || file.endsWith(entries[0]!));
            writeFileSync(join(app, 'user.mjs'), `import * as m from './${out}/${entry}'; ${show}`);
            expect((await runNode(join(app, 'user.mjs'))).stdout).toBe(prints);
          }
        }
      });
    }
  }

  test('source maps point to the source from every folder', async () => {
    const app = await project({ files: components });
    const built = await runZntcInDir(app, [
      '--bundle',
      'src/index.js',
      '--format=esm',
      '--preserve-modules',
      '--sourcemap',
      '--outdir',
      'dist',
    ]);
    expect(built.exitCode, built.stderr).toBe(0);
    for (const name of ['button/index.js', 'input/index.js']) {
      const file = join(app, 'dist', name);
      const link = /sourceMappingURL=(.*)$/m.exec(readFileSync(file, 'utf8'))?.[1];
      expect(existsSync(resolve(dirname(file), link!)), name).toBe(true);
      const map = JSON.parse(readFileSync(`${file}.map`, 'utf8'));
      expect(map.sourcesContent).toEqual([
        components[`app/src/${name}` as keyof typeof components],
      ]);
    }
  });

  test('the API gives the same names, also for a relative root and a CommonJS entry', async () => {
    const app = await project({
      files: {
        ...projects['a dependency']!.files,
        'app/old/index.cjs': "exports.a = require('./a/index.cjs').a;",
        'app/old/a/index.cjs': "exports.a = require('../b/index.cjs').b;",
        'app/old/b/index.cjs': 'exports.b = 1;',
      },
    });
    const { build } = await import('../../../packages/core/index');
    const before = process.cwd();
    process.chdir(app);
    try {
      for (const format of ['esm', 'cjs'] as const) {
        for (const [entry, preserveModulesRoot, names] of [
          ['src/index.js', undefined, projects['a dependency']!.names],
          ['src/index.js', 'src', projects['a dependency']!.rooted],
          ['old/index.cjs', undefined, ['a/index.js', 'b/index.js', 'index.js']],
        ] as const) {
          const result = await build({
            entryPoints: [entry],
            format,
            preserveModules: true,
            preserveModulesRoot,
          });
          expect(result.errors).toEqual([]);
          // The entry of a CommonJS library loads a file of its own, whose name has a hash.
          const files = result.outputFiles.map((file) => file.path);
          expect(files.filter((file) => !/-[0-9a-f]{8}\.js$/.test(file)).sort()).toEqual([
            ...names,
          ]);
        }
      }
    } finally {
      process.chdir(before);
    }
  });
});
