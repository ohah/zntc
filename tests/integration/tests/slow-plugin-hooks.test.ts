import { expect, spyOn, test } from 'bun:test';
import { mkdtempSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { build, vitePlugin } from '../../../packages/core/index';

// A build waits for a hook however long it takes. It says for which one after half a minute, which
// passes in a moment here.
test('a slow hook is waited for and named', async () => {
  const dir = realpathSync(mkdtempSync(join(tmpdir(), 'zntc-slow-hooks-')));
  const setTimer = globalThis.setTimeout;
  const timers = spyOn(globalThis, 'setTimeout').mockImplementation(((run: () => void, ms = 0) =>
    setTimer(run, ms === 30_000 ? 20 : ms)) as typeof setTimeout);
  const warned = spyOn(console, 'warn').mockImplementation(() => {});
  try {
    const entry = join(dir, 'main.js');
    writeFileSync(entry, 'console.log("first");');
    const slow = vitePlugin({
      name: 'slow',
      async transform(code) {
        await Bun.sleep(150);
        return code.replace('first', 'second');
      },
      async buildEnd() {
        await Bun.sleep(150);
      },
    });
    const quick = vitePlugin({ name: 'quick', renderChunk: async (code) => `${code}/* quick */` });
    const result = await build({ entryPoints: [entry], plugins: [slow, quick] });
    await Bun.sleep(50);

    expect(result.errors).toEqual([]);
    expect(result.outputFiles[0].text).toMatch(/second[^]*quick/);
    expect(warned.mock.calls.map(([text]) => text)).toEqual([
      `Plugin "slow" is still running transform (${entry})`,
      'Plugin "slow" is still running buildEnd',
    ]);
  } finally {
    timers.mockRestore();
    warned.mockRestore();
    rmSync(dir, { recursive: true, force: true });
  }
});
