import { afterEach, describe, expect, test } from 'bun:test';
import { existsSync, readdirSync, realpathSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runNode, runZntcInDir } from './helpers';

// 두 출력이 한 이름을 가지면 `error: OutputPathCollision` 한 줄로 끝나, 어느 파일인지도 고칠 방법도 몰랐다.
const files = {
  'package.json': '{"type":"module"}',
  'src/lib.js': "export * from './a/index.js'; export * from './b/index.js';",
  'src/a/index.js': "export const a = 'a';",
  'src/b/index.js': "export const b = 'b';",
  'top.js': "export * from './index.js'; export * from './src/a/index.js';",
  'index.js': "export const c = 'c';",
  'src/index.js': "export { t } from './index.ts';",
  'src/index.ts': 'export const t = 1;',
  'src/lazy.js': "export const all = [() => import('./a/index.js'), () => import('./b/index.js')];",
  'src/images.js': "import a from './a/logo.png'; import b from './b/logo.png'; console.log(a, b);",
  'src/a/logo.png': 'one',
  'src/b/logo.png': 'two',
  'old/index.cjs': "exports.both = require('./index.js').t;",
  'old/index.js': 'export const t = 1;',
  'only.cjs': 'exports.one = 1;',
  'types/x.ts': 'export const x = 1;',
  'types/x.tsx': 'export const x = 2;',
};
const preserve = ['--preserve-modules', '--outdir', 'out'];

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});
async function project() {
  const fixture = await createFixture(files);
  cleanup = fixture.cleanup;
  const dir = realpathSync(fixture.dir);
  const build = (...args: string[]) =>
    runZntcInDir(dir, ['--bundle', '--format=esm', '--loader:.png=file', ...args]);
  return { dir, build };
}

describe('output files with one name', () => {
  for (const [name, args, output, sources, advice] of [
    [
      'preserved, outside of the root',
      ['top.js', ...preserve, '--preserve-modules-root=src/a'],
      'index.js',
      ['src/a/index.js', 'index.js'],
      '',
    ],
    [
      'preserved, only the extension differs',
      ['src/index.js', ...preserve, '--preserve-modules-root=src'],
      'index.js',
      ['src/index.js', 'src/index.ts'],
      'Rename one of the files.',
    ],
    [
      'preserved, a CommonJS entry',
      ['old/index.cjs', ...preserve, '--format=cjs'],
      'index.js',
      ['old/index.cjs', 'old/index.js'],
      'Rename one of the files.',
    ],
    [
      'preserved, the file behind a CommonJS entry',
      ['only.cjs', ...preserve, '--format=cjs', '--chunk-names=only'],
      'only.js',
      ['only.cjs'],
      'Add [hash] to --chunk-names.',
    ],
    [
      'entries',
      [
        'src/a/index.js',
        'src/b/index.js',
        '--splitting',
        '--entry-names=[name]',
        '--outdir',
        'out',
      ],
      'index.js',
      ['src/a/index.js', 'src/b/index.js'],
      'Add [hash] to --entry-names',
    ],
    [
      'chunks',
      ['src/lazy.js', '--splitting', '--chunk-names=[name]', '--outdir', 'out'],
      'index.js',
      ['src/a/index.js', 'src/b/index.js'],
      'or --chunk-names',
    ],
    [
      'assets',
      ['src/images.js', '--asset-names=[name]', '--outdir', 'out'],
      'logo.png',
      ['src/a/logo.png', 'src/b/logo.png'],
      'Add [hash] to --asset-names.',
    ],
  ] as [string, string[], string, string[], string][]) {
    test(name, async () => {
      const { dir, build } = await project();
      const failed = await build(...args);
      expect(failed.exitCode).toBe(1);
      expect(failed.stderr).toContain('ZNTC0207');
      expect(failed.stderr).toContain(`"${output}"`);
      for (const source of sources) expect(failed.stderr).toContain(join(dir, source));
      expect(failed.stderr).not.toContain('OutputPathCollision');
      expect(existsSync(join(dir, 'out'))).toBe(false);
      if (advice) {
        expect(failed.stderr).toContain(advice);
        expect(failed.stderr).not.toContain('--preserve-modules-root');
        return;
      }
      // 오류가 알려 준 폴더로 다시 하면 된다.
      const root = /--preserve-modules-root=(\S+)/.exec(failed.stderr)?.[1];
      expect(root).toBeDefined();
      const built = await build(...args, `--preserve-modules-root=${root}`);
      expect(built.exitCode, built.stderr).toBe(0);
      const entry = readdirSync(join(dir, 'out'), { recursive: true, encoding: 'utf8' }).find(
        (path) => path.endsWith('top.js'),
      )!;
      writeFileSync(
        join(dir, 'user.js'),
        `import * as m from './out/${entry}'; console.log(Object.values(m).join());`,
      );
      expect((await runNode(join(dir, 'user.js'))).stdout).toBe('a,c');
    });
  }

  test('build() without an output folder', async () => {
    const { build } = await import('../../../packages/core/index');
    const { dir } = await project();
    const result = await build({
      entryPoints: [join(dir, 'src/index.js')],
      format: 'esm',
      preserveModules: true,
    });
    expect(result.hasErrors).toBe(true);
    expect(result.errors.length).toBe(1);
    expect(result.errors[0]!.text).toContain(join(dir, 'src/index.js'));
    expect(result.errors[0]!.text).toContain(join(dir, 'src/index.ts'));
  });

  test('paths of the command line and transpiled folders', async () => {
    const { dir, build } = await project();
    const same = await build('src/lib.js', '-o', 'out/x.js', '--metafile=out/x.js');
    expect(same.exitCode).toBe(1);
    expect(same.stderr).toContain("more than one file would be written as 'out/x.js'");
    const folder = await runZntcInDir(dir, ['types', '--outdir', 'out']);
    expect(folder.exitCode).toBe(1);
    expect(folder.stderr).toContain("more than one file would be written as 'out/x.js'");
    expect(folder.stderr).toContain('types/x.ts');
    expect(folder.stderr).toContain('types/x.tsx');
    expect(existsSync(join(dir, 'out'))).toBe(false);
  });
});
