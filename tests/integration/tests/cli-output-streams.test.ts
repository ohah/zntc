import { afterAll, describe, expect, test } from 'bun:test';
import { execFileSync } from 'node:child_process';
import { readFile } from 'node:fs/promises';
import { join } from 'node:path';
import { createFixture, runZntc, ZNTC_BIN } from './helpers';

describe('CLI output streams', () => {
  const cleanups: (() => Promise<void>)[] = [];
  afterAll(async () => {
    for (const cleanup of cleanups) await cleanup();
  });

  // A shared file keeps one write position for every process that inherits it. Writing at
  // offsets counted from zero destroyed what was already there.
  test('output appended to a file keeps what the file held', async () => {
    const { dir, cleanup } = await createFixture({ 'a.ts': 'let a: number = 1;' });
    cleanups.push(cleanup);
    execFileSync(
      'sh',
      [
        '-c',
        'echo kept > log; "$0" a.ts >> log; "$0" missing.ts 2>> log; echo end >> log',
        ZNTC_BIN,
      ],
      {
        cwd: dir,
      },
    );
    const log = (await readFile(join(dir, 'log'), 'utf8')).split('\n');
    expect(log.slice(0, 2)).toEqual(['kept', 'let a = 1;']);
    expect(log.join('\n')).toContain('FileNotFound');
    expect(log.at(-2)).toBe('end');
  });

  test.skipIf(process.platform === 'win32')('a device can be the output file', async () => {
    const { dir, cleanup } = await createFixture({ 'a.ts': 'let a: number = 1;' });
    cleanups.push(cleanup);
    const result = await runZntc([join(dir, 'a.ts'), '-o', '/dev/null']);
    expect(result.exitCode).toBe(0);
    expect(result.stderr).toBe('');
  });
});
