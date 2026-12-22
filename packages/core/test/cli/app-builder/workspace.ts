import { readdirSync, symlinkSync } from 'node:fs';
import { dirname } from 'node:path';

import {
  expect,
  join,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  runCli,
  tmpdir,
  writeFileSync,
} from './helpers';

/**
 * Build `apps/web` of a workspace made of `files` and return all its output.
 * `link` builds it through a symbolic link of that name instead.
 */
export function buildWorkspace(
  files: Record<string, string>,
  { link, args = [] }: { link?: string; args?: string[] } = {},
): string {
  const workspace = mkdtempSync(join(tmpdir(), 'zntc-app-outside-'));
  try {
    for (const [path, contents] of Object.entries(files)) {
      mkdirSync(dirname(join(workspace, path)), { recursive: true });
      writeFileSync(join(workspace, path), contents);
    }
    let app = join(workspace, 'apps/web');
    if (link) {
      symlinkSync(app, join(workspace, link), 'dir');
      app = join(workspace, link);
    }
    const outdir = join(workspace, 'out');
    const { exitCode, stderr } = runCli(['build', app, '--outdir', outdir, ...args], {
      cwd: workspace,
    });
    expect(stderr).not.toContain('error');
    expect(exitCode).toBe(0);
    // What is outside the app is only read.
    for (const [path, contents] of Object.entries(files)) {
      expect(readFileSync(join(workspace, path), 'utf8')).toBe(contents);
    }
    return readdirSync(outdir, { withFileTypes: true })
      .filter((entry) => entry.isFile())
      .map((entry) => readFileSync(join(outdir, entry.name), 'utf8'))
      .join('\n');
  } finally {
    rmSync(workspace, { recursive: true, force: true });
  }
}
