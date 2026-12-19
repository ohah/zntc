import {
  describe,
  test,
  expect,
  mkdtempSync,
  writeFileSync,
  rmSync,
  spawnSync,
  tmpdir,
  join,
  runCli,
} from '../../helpers';

describe('CLI: zntc.config BuildOptions > format and target', () => {
  test('config 의 format 머지 — CLI 미지정 시 적용', () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-cfg-format-'));
    writeFileSync(join(dir, 'entry.ts'), "console.log('hi');");
    writeFileSync(
      join(dir, 'zntc.config.json'),
      JSON.stringify({ format: 'iife', globalName: 'G' }),
    );
    const { stdout, exitCode } = runCli(['--bundle', join(dir, 'entry.ts')], { cwd: dir });
    expect(exitCode).toBe(0);
    expect(stdout).toContain('var G');
    rmSync(dir, { recursive: true, force: true });
  });

  test('config 의 target 머지 — CLI 미지정 시 적용', () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-cfg-target-'));
    writeFileSync(
      join(dir, 'entry.ts'),
      'const arr = [1, 2, 3];\nconst [a, ...rest] = arr;\nconsole.log(JSON.stringify([a, rest]));',
    );
    writeFileSync(join(dir, 'zntc.config.json'), JSON.stringify({ target: 'es5' }));
    const { stdout, exitCode } = runCli(['--bundle', join(dir, 'entry.ts')], { cwd: dir });
    expect(exitCode).toBe(0);
    // ES5 has neither array binding patterns nor rest syntax. The helper
    // used to consume the iterable is an implementation detail.
    expect(stdout).not.toMatch(/\b(?:const|let|var)\s*\[/);
    expect(stdout).not.toContain('...rest');
    const run = spawnSync('node', ['-e', stdout], { encoding: 'utf8' });
    expect(run.status, run.stderr).toBe(0);
    expect(JSON.parse(run.stdout)).toEqual([1, [2, 3]]);
    rmSync(dir, { recursive: true, force: true });
  });
});
