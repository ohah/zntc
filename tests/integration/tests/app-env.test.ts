import { expect, test } from 'bun:test';
import { buildAppSync, loadEnv, prepareAppDevSync } from '@zntc/core';
import { readFileSync, unlinkSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:net';
import { join } from 'node:path';
import { createFixture, ZNTC_BIN } from './helpers';

const files = {
  'index.html':
    '<title>%VITE_APP_VALUE%:%VITE_APP_OVERRIDE%</title><script type="module" src="/entry.js"></script>',
  'entry.js':
    'console.log(import.meta.env.VITE_APP_VALUE, import.meta.env.VITE_APP_OVERRIDE, import.meta.env);',
  '.env': 'VITE_APP_VALUE=BASE_MARKER\nVITE_APP_OVERRIDE=file-value\nPRIVATE=never-publish',
};

test('app API consults the live shell only for declared keys and keeps loadEnv file-only', async () => {
  const fx = await createFixture(files);
  const original = process.env.VITE_APP_OVERRIDE;
  const hidden = process.env.VITE_ONLY_IN_SHELL;
  try {
    process.env.VITE_ONLY_IN_SHELL = 'never-publish';
    for (const value of ['changed-after-init', '']) {
      process.env.VITE_APP_OVERRIDE = value;
      expect(loadEnv('production', fx.dir).VITE_APP_OVERRIDE).toBe('file-value');
      buildAppSync({ root: fx.dir });
      prepareAppDevSync({ root: fx.dir, outdir: 'dev' });
      for (const subdir of ['dist', 'dev']) {
        expect(readFileSync(join(fx.dir, subdir, 'index.html'), 'utf8')).toContain(
          '<title>BASE_MARKER:' + value + '</title>',
        );
      }
      // Each build can leave earlier content-hashed chunks in dist.
      const dir = join(fx.dir, 'dist');
      const page = readFileSync(join(dir, 'index.html'), 'utf8');
      const script = page.match(/src="\/([^"]+\.js)"/)?.[1];
      if (!script) throw new Error('Missing app script in ' + page);
      const js = readFileSync(join(dir, script), 'utf8');
      expect(js).toContain(JSON.stringify(value));
      expect(js).not.toContain('file-value');
      expect(js).not.toContain('never-publish');
    }
  } finally {
    if (original === undefined) delete process.env.VITE_APP_OVERRIDE;
    else process.env.VITE_APP_OVERRIDE = original;
    if (hidden === undefined) delete process.env.VITE_ONLY_IN_SHELL;
    else process.env.VITE_ONLY_IN_SHELL = hidden;
    await fx.cleanup();
  }
});

async function availablePort(): Promise<number> {
  const socket = createServer();
  return new Promise((resolve, reject) => {
    socket.once('error', reject);
    socket.listen(0, '127.0.0.1', () => {
      const { port } = socket.address() as { port: number };
      socket.close(() => resolve(port));
    });
  });
}

test('native dev observes env creation during output directory changes, edits and deletion', async () => {
  const port = await availablePort();
  const fx = await createFixture(files);
  const proc = Bun.spawn({
    cmd: [ZNTC_BIN, 'dev', '.', '--host=127.0.0.1', '--port=' + port, '--clean'],
    cwd: fx.dir,
    env: { ...process.env, VITE_APP_OVERRIDE: 'shell-value', VITE_ONLY_IN_SHELL: 'never-publish' },
    stdout: 'ignore',
    stderr: 'ignore',
  });
  async function waitForValue(value: string) {
    const deadline = Date.now() + 6000;
    const url = 'http://127.0.0.1:' + port + '/';
    while (Date.now() < deadline) {
      if (proc.exitCode !== null) throw new Error('dev server exited with ' + proc.exitCode);
      const page = await fetch(url, { signal: AbortSignal.timeout(1000) })
        .then((r) => r.text())
        .catch(() => '');
      if (page.includes('<title>' + value + ':shell-value</title>')) {
        const js = await fetch(url + 'bundle.js', { signal: AbortSignal.timeout(2000) }).then((r) =>
          r.text(),
        );
        if (js.includes(value) && js.includes('shell-value')) {
          expect(js).not.toContain('never-publish');
          return;
        }
      }
      await Bun.sleep(70);
    }
    throw new Error('HTML and JavaScript did not both reflect ' + value);
  }
  try {
    await waitForValue('BASE_MARKER');
    const sentinel = join(fx.dir, '.zntc-dev/keep');
    const path = join(fx.dir, '.env.development.local');
    // A directory notification can arrive before the missing file is armed.
    writeFileSync(sentinel, 'preserved');
    for (const marker of ['EDIT_ONE', 'EDIT_TWO']) {
      writeFileSync(path, 'VITE_APP_VALUE=' + marker);
      await waitForValue(marker);
    }
    unlinkSync(path);
    await waitForValue('BASE_MARKER');
    expect(readFileSync(sentinel, 'utf8')).toBe('preserved');
  } finally {
    proc.kill();
    await proc.exited;
    await fx.cleanup();
  }
}, 30000);
