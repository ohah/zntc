import {
  describe,
  expect,
  join,
  mkdirSync,
  readFileSync,
  runCli,
  test,
  writeFileSync,
} from '../helpers';
import { useBundleFixture } from '../bundle/fixture';

describe('CLI: arg parsing > zntc bundle', () => {
  const fixture = useBundleFixture();

  test('is the same as --bundle', () => {
    const cwd = fixture.dir();
    const args = ['entry.ts', '--format=esm', '--minify'];
    const command = runCli(['bundle', ...args], { cwd });
    const flag = runCli(['--bundle', ...args], { cwd });
    expect(command.exitCode).toBe(0);
    expect(command.stdout).toContain('Hello');
    expect(command.stdout).toBe(flag.stdout);
  });

  test('--help and a missing entry both explain the command', () => {
    const help = runCli(['bundle', '--help']);
    expect(help.exitCode).toBe(0);
    expect(help.stdout).toContain('Usage: zntc bundle');

    const empty = runCli(['bundle', '--no-config'], { cwd: fixture.dir() });
    expect(empty.exitCode).toBe(1);
    expect(empty.stderr).toContain('Usage: zntc bundle');
  });

  test('only the first argument is a command', () => {
    const cwd = fixture.dir();
    mkdirSync(join(cwd, 'bundle'));
    writeFileSync(join(cwd, 'bundle', 'index.ts'), 'console.log("INSIDE" as string);');
    const { exitCode } = runCli(['bundle', './bundle/index.ts', '-o', 'bundle/out.js'], { cwd });
    expect(exitCode).toBe(0);
    expect(readFileSync(join(cwd, 'bundle', 'out.js'), 'utf8')).toContain('INSIDE');
  });
});
