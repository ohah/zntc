import {
  describe,
  test,
  expect,
  existsSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  spawnSync,
  writeFileSync,
  rmSync,
  join,
  resolve,
  runCli,
} from '../helpers';
import { useBundleFixture } from './fixture';

describe('CLI: bundle output files', () => {
  const fixture = useBundleFixture();

  test('분할 청크 이름에 상위 경로가 있으면 출력 폴더 밖에 저장하지 않는다', () => {
    const root = join(fixture.dir(), 'path-check');
    const result = runCli([
      '--bundle',
      fixture.entryPoint(),
      '--format=esm',
      '--splitting',
      '--outdir',
      join(root, 'dist'),
      '--entry-names=../outside/[name]',
      '--allow-overwrite',
    ]);
    expect(result.exitCode).toBe(1);
    expect(result.stderr).toContain('escapes the output directory');
    expect(existsSync(join(root, 'outside'))).toBe(false);
  });

  test('분할 출력의 하위 폴더와 소스맵을 유지하고 동적 import가 실행된다', () => {
    const dir = fixture.dir();
    const entry = join(dir, 'dynamic.ts');
    writeFileSync(entry, 'import("./lazy").then(m => console.log(m.value));');
    writeFileSync(join(dir, 'lazy.ts'), 'export const value = "READY";');
    const out = join(dir, 'split-out');
    const result = runCli([
      '--bundle',
      entry,
      '--format=esm',
      '--splitting',
      '--sourcemap',
      '--outdir',
      out,
      '--entry-names=entries/[name]',
      '--chunk-names=chunks/[name]-[hash]',
    ]);
    expect(result.exitCode).toBe(0);
    const run = spawnSync('node', [join(out, 'entries', 'dynamic.js')], { encoding: 'utf8' });
    expect(run.status).toBe(0);
    expect(run.stdout.trim()).toBe('READY');
    const chunks = readdirSync(join(out, 'chunks')).filter((f) => f.endsWith('.js'));
    expect(chunks).toHaveLength(1);
    for (const path of ['entries/dynamic.js', `chunks/${chunks[0]}`]) {
      const map = JSON.parse(readFileSync(join(out, path + '.map'), 'utf8'));
      expect(map.file).toBe(path);
    }
  });

  test('번들 + --sourcemap + -o', () => {
    const outFile = join(fixture.dir(), 'bundle-sm.js');
    const { exitCode } = runCli(['--bundle', fixture.entryPoint(), '--sourcemap', '-o', outFile]);
    expect(exitCode).toBe(0);
    expect(existsSync(outFile + '.map')).toBe(true);
  });

  test('번들 + --metafile', () => {
    const outDir = join(fixture.dir(), 'meta-out');
    const { exitCode } = runCli([
      '--bundle',
      fixture.entryPoint(),
      '--metafile',
      '--outdir',
      outDir,
    ]);
    expect(exitCode).toBe(0);
    expect(existsSync(resolve('meta.json'))).toBe(true);
    rmSync(resolve('meta.json'), { force: true });
  });

  test('번들 + --profile emits profile report', () => {
    const { stderr, exitCode } = runCli([
      '--bundle',
      fixture.entryPoint(),
      '--profile=all',
      '--profile-format=table',
      '-o',
      join(fixture.dir(), 'profile-bundle.js'),
    ]);
    expect(exitCode).toBe(0);
    expect(stderr).not.toContain('unknown option');
    expect(stderr).toContain('=== ZNTC Profile ===');
  });

  test('번들 + --clean (outdir 정리 후 빌드)', () => {
    const outDir = join(fixture.dir(), 'clean-out');
    mkdirSync(outDir, { recursive: true });
    writeFileSync(join(outDir, 'stale.js'), 'stale');

    const { exitCode } = runCli(['--bundle', fixture.entryPoint(), '--outdir', outDir, '--clean']);
    expect(exitCode).toBe(0);
    expect(existsSync(join(outDir, 'stale.js'))).toBe(false);
  });
});
