import { afterEach, describe, expect, test } from 'bun:test';
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

// 입력은 절대 경로, 출력은 출력 폴더에서 시작하는 이름이었고 한 파일로 묶으면 이름과 상관없이 `bundle.js` 였다.
const files = {
  'app/src/index.js':
    "import { shared } from '../../shared/s.js'; import { dep } from 'dep'; console.log(shared, dep); import('./lazy.js');",
  'app/src/lazy.js': "export { shared as lazy } from '../../shared/s.js';",
  'app/node_modules/dep/package.json': '{"name":"dep","main":"index.js"}',
  'app/node_modules/dep/index.js': "exports.dep = require('./part.js');",
  'app/node_modules/dep/part.js': 'module.exports = 1;',
  'shared/s.js': 'export const shared = 2;',
};
const inputs = [
  '../shared/s.js',
  'node_modules/dep/index.js',
  'node_modules/dep/part.js',
  'src/index.js',
  'src/lazy.js',
];

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('paths in the metafile start at the working directory', () => {
  for (const [name, args] of Object.entries({
    'one file': ['-o', 'dist/js/app.js'],
    'one file with --outdir': ['--outdir', 'dist'],
    splitting: ['--splitting', '--outdir', 'dist'],
    'splitting, absolute': ['--splitting', '--outdir', '{root}/dist'],
    'preserve-modules': ['--preserve-modules', '--preserve-modules-root=src', '--outdir', 'dist'],
  })) {
    test(name, async () => {
      const fixture = await createFixture(files);
      cleanup = fixture.cleanup;
      const root = join(fixture.dir, 'app');
      const built = await runZntcInDir(root, [
        '--bundle',
        'src/index.js',
        '--format=esm',
        '--metafile=meta.json',
        ...args.map((arg) => arg.replace('{root}', root)),
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      const text = readFileSync(join(root, 'meta.json'), 'utf8');
      expect(text).not.toContain(fixture.dir);
      const meta = JSON.parse(text);
      // 헬퍼처럼 파일이 아닌 모듈의 이름은 그대로다.
      expect(
        Object.keys(meta.inputs)
          .filter((path) => !path.startsWith('\0'))
          .sort(),
      ).toEqual(inputs);
      expect(
        meta.inputs['src/index.js'].imports.map((item: { path: string }) => item.path).sort(),
      ).toEqual(['../shared/s.js', 'node_modules/dep/index.js', 'src/lazy.js']);
      const outputs = Object.entries<{ bytes: number }>(meta.outputs);
      expect(outputs.length).toBeGreaterThan(0);
      for (const [path, { bytes }] of outputs) {
        expect(path.startsWith('dist/'), path).toBe(true);
        expect(existsSync(join(root, path)), path).toBe(true);
        expect(readFileSync(join(root, path)).length).toBe(bytes);
      }
    });
  }

  for (const args of [[], ['--sourcemap'], ['--splitting']]) {
    test(`a page ${args.join(' ')}`.trim(), async () => {
      const fixture = await createFixture({
        ...files,
        'app/index.html': '<script type="module" src="./src/index.js"></script>',
      });
      cleanup = fixture.cleanup;
      const built = await runZntcInDir(fixture.dir, [
        'build',
        'app',
        '--metafile=meta.json',
        ...args,
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      const meta = JSON.parse(readFileSync(join(fixture.dir, 'meta.json'), 'utf8'));
      expect(Object.keys(meta.inputs)).toContain('app/src/index.js');
      const outputs = Object.entries<{ bytes: number }>(meta.outputs);
      expect(outputs.length).toBeGreaterThan(0);
      for (const [path, { bytes }] of outputs) {
        expect(path.startsWith('app/dist/'), path).toBe(true);
        expect(existsSync(join(fixture.dir, path)), path).toBe(true);
        expect(readFileSync(join(fixture.dir, path)).length).toBe(bytes);
      }
    });
  }
});
