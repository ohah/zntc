import {
  describe,
  test,
  expect,
  cpSync,
  mkdtempSync,
  rmSync,
  mkdirSync,
  readdirSync,
  tmpdir,
  join,
  resolve,
  BIN_DIR,
  RUNTIME,
  shellQuote,
  readRedirectedProcessOutput,
  runCli,
  writeFileSync,
} from './helpers';
import { pathToFileURL } from 'node:url';

describe('CLI: bootstrap', () => {
  test('plain CSS builds skip server, banner, React Native and crypto modules', () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-cli-build-'));
    try {
      writeFileSync(join(dir, 'index.html'), '<script type="module" src="./main.js"></script>');
      writeFileSync(join(dir, 'main.js'), 'import "./main.css"; console.log("ok");');
      writeFileSync(join(dir, 'main.css'), 'body { color: green }');
      const hook = join(dir, 'check.mjs');
      writeFileSync(
        hook,
        `import { registerHooks } from 'node:module';
        const unused = new Set([
          'node:http', 'node:https', 'node:net', 'node:crypto',
          './serve-access.mjs', './banner.mjs', './rn-dev-input.mjs', './rn-asset-copy.mjs',
        ]);
        function check(name) {
          if (unused.has(name)) throw new Error('unexpected CLI dependency ' + name);
        }
        const builtin = process.getBuiltinModule;
        process.getBuiltinModule = (name) => {
          check(name);
          return builtin(name);
        };
        registerHooks({
          resolve(name, context, next) {
            check(name);
            return next(name, context);
          },
        });`,
      );
      const result = runCli(['build', dir, '--minify', '--sourcemap'], {
        cwd: dir,
        env: { ...process.env, NODE_OPTIONS: `--import=${pathToFileURL(hook).href}` },
      });
      expect(result.stderr).not.toContain('unexpected CLI dependency');
      expect(result.exitCode, result.stderr).toBe(0);
      expect(readdirSync(join(dir, 'dist')).some((name) => name.endsWith('.css'))).toBe(true);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test('prints actionable setup error when built JS dist is missing', () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-cli-bootstrap-'));
    try {
      const binDir = join(dir, 'bin');
      mkdirSync(binDir, { recursive: true });
      for (const f of readdirSync(BIN_DIR)) {
        if (f.endsWith('.mjs')) cpSync(resolve(BIN_DIR, f), join(binDir, f));
      }

      const result = readRedirectedProcessOutput(
        [RUNTIME, join(binDir, 'zntc.mjs'), '--help'].map(shellQuote).join(' '),
      );

      expect(result.exitCode).toBe(1);
      expect(result.stderr).toContain('error: @zntc/core JS bundle is missing');
      expect(result.stderr).toContain('help: run `bun run --cwd packages/core build:js`');
      expect(result.stderr).not.toContain('../index.ts');
      expect(result.stderr).not.toContain('packages/shared/index');
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test('--test262 without path reports usage instead of running a normal build', () => {
    const result = runCli(['--test262']);
    expect(result.exitCode).toBe(1);
    expect(result.stderr).toContain('Usage');
    expect(result.stderr).not.toContain('unknown option');
  });
});

// ─── Transpile 모드 ───
