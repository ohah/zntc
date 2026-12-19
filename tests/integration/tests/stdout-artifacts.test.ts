import { expect, test } from 'bun:test';
import { join } from 'node:path';
import { existsSync } from 'node:fs';
import { createFixture, runZntc } from './helpers';

test('stdout rejects a bundle requiring a Worker file before publishing any artifacts', async () => {
  const { dir, cleanup } = await createFixture({
    'entry.js': 'new Worker(new URL("./worker.js", import.meta.url), { type: "module" });',
    'worker.js': 'console.log("ready");',
  });
  try {
    const meta = join(dir, 'meta.json');
    const result = await runZntc([
      '--bundle',
      join(dir, 'entry.js'),
      '--format=esm',
      '--metafile=' + meta,
    ]);
    expect(result.exitCode).not.toBe(0);
    expect(result.stdout).toBe('');
    expect(result.stderr).toContain('additional output files');
    expect(existsSync(meta)).toBe(false);
  } finally {
    await cleanup();
  }
});
