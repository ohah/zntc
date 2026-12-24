import {
  describe,
  expect,
  join,
  mkdirSync,
  mkdtempSync,
  rmSync,
  runCli,
  test,
  tmpdir,
  writeFileSync,
} from '../../helpers';

describe('CLI: Vite-style app builder > build errors', () => {
  test('says what is wrong with the source and where', () => {
    const cwd = mkdtempSync(join(tmpdir(), 'zntc-cli-app-error-'));
    try {
      mkdirSync(join(cwd, 'src'));
      writeFileSync(
        join(cwd, 'index.html'),
        '<!doctype html><script type="module" src="/src/main.ts"></script>',
      );
      writeFileSync(join(cwd, 'src/main.ts'), 'const ok = 1;\n  const = 2;\n');
      const { exitCode, stderr } = runCli(['build'], { cwd });
      expect(exitCode).toBe(1);
      expect(stderr).toContain('Binding pattern expected');
      expect(stderr).toMatch(/src[\\/]main\.ts:2:9/);
      // The internal name of the failure explains nothing.
      expect(stderr).not.toContain('BundleFailed');
    } finally {
      rmSync(cwd, { recursive: true, force: true });
    }
  });
});
