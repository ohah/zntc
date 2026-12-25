import {
  describe,
  test,
  expect,
  mkdtempSync,
  writeFileSync,
  readFileSync,
  rmSync,
  mkdirSync,
  tmpdir,
  join,
  runCli,
  builtFile,
} from '../helpers';

describe('CLI: Vite-style app builder > styles > build collisions', () => {
  for (const flags of [[], ['--no-splitting']]) {
    test('the page keeps its own sheet and the one of a script, both main.css ' + flags, () => {
      const dir = mkdtempSync(join(tmpdir(), 'zntc-app-css-collision-'));
      mkdirSync(join(dir, 'src'), { recursive: true });
      writeFileSync(
        join(dir, 'index.html'),
        '<link rel="stylesheet" href="/src/main.css"><script type="module" src="/src/main.ts"></script>',
      );
      writeFileSync(join(dir, 'src', 'main.css'), '.linked{color:red}');
      // Its sheet takes the name of the script.
      writeFileSync(join(dir, 'src', 'main.ts'), "import './other.css';\nconsole.log('ok');");
      writeFileSync(join(dir, 'src', 'other.css'), '.imported{color:blue}');

      const outdir = join(dir, 'dist');
      const args = ['build', dir, '--outdir', outdir, ...flags];
      const { exitCode, stderr } = runCli(args, { cwd: dir });
      expect(exitCode, stderr).toBe(0);
      const html = readFileSync(join(outdir, 'index.html'), 'utf8');
      const linked = builtFile(outdir, 'src/main.css');
      const imported = builtFile(outdir, 'main.css');
      expect(html).toContain('href="/' + linked + '"');
      expect(html).toContain('href="/' + imported + '"');
      expect(readFileSync(join(outdir, linked), 'utf8')).toContain('.linked');
      expect(readFileSync(join(outdir, imported), 'utf8')).toContain('.imported');
      rmSync(dir, { recursive: true, force: true });
    });
  }
});
