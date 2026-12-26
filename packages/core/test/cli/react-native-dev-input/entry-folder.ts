import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { describe, expect, runCli, test } from '../helpers';
import { loadBuildRnDevServerInput } from './helpers';

describe('zntc dev --platform=react-native: the folder of the app', () => {
  // A config that throws tells which one was read, before anything needs React Native.
  const files = {
    'zntc.config.mjs': "throw new Error('config of the repository');",
    'apps/mobile/package.json': '{}',
    'apps/mobile/zntc.config.mjs': "throw new Error('config of the app');",
    'apps/mobile/index.js': '',
    'apps/mobile/src/index.js': '',
    'apps/mobile/src/deep/index.js': '',
  };
  for (const [from, args] of [
    ['apps/mobile', ['index.js']],
    ['apps/mobile', ['src/index.js']],
    ['apps/mobile', ['./src/deep/index.js']],
    ['.', ['apps/mobile/index.js']],
    ['.', ['apps/mobile/src/index.js']],
    ['.', ['src/index.js', '--rn-project-root=apps/mobile']],
  ] as const) {
    test(`${args.join(' ')} in ${from} reads the config of the app`, () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), 'zntc-rn-folder-')));
      try {
        for (const [name, text] of Object.entries(files)) {
          mkdirSync(dirname(join(root, name)), { recursive: true });
          writeFileSync(join(root, name), text);
        }
        const cwd = join(root, from);
        const result = runCli(['dev', ...args, '--platform=react-native'], { cwd });
        expect(result.stderr).toContain('config of the app');
        expect(result.exitCode).toBe(1);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    });
  }

  test('an absolute entry inside the project is named from the project', async () => {
    const buildRnDevServerInput = await loadBuildRnDevServerInput();
    const root = join(tmpdir(), 'app');
    const entry = (path: string) =>
      buildRnDevServerInput({ entryPoints: [path] }, { root })?.bundle.entry;
    expect(entry(join(root, 'src/index.js'))).toBe(join('src', 'index.js'));
    expect(entry('src/index.js')).toBe('src/index.js');
    expect(entry(join(tmpdir(), 'other/index.js'))).toBe(join(tmpdir(), 'other/index.js'));
  });
});
