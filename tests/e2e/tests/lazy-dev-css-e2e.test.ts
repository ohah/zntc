import { test, expect } from '@playwright/test';
import { findFreePort, waitForServer } from '@zntc/test-helpers';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';

const CLI = resolve(__dirname, '../../../packages/core/bin/zntc.mjs');

test('lazy dev keeps the entry stylesheet in its place in the cascade', async ({ page }) => {
  const port = await findFreePort();
  const dir = await mkdtemp(join(tmpdir(), 'zntc-lazy-css-'));
  const put = (name: string, text: string) => writeFile(join(dir, name), text);
  // The HTML already links the entry CSS. A theme loaded before the module runs should win.
  await put(
    'index.html',
    `<!doctype html><html><head></head><body>
      <script>
        const theme = document.createElement('style');
        theme.textContent = 'body { color: blue }';
        document.head.appendChild(theme);
      </script>
      <script type="module" src="/main.js"></script>
    </body></html>`,
  );
  await put('main.js', 'import "./own.css"; document.body.dataset.ready = "yes";');
  await put('own.css', 'body { color: red; background: yellow }');
  const server = spawn(process.execPath, [CLI, 'dev', dir, '--port', String(port), '--lazy']);
  try {
    await waitForServer(port);
    await page.goto(`http://localhost:${port}/`);
    const body = page.locator('body');
    await expect(body).toHaveAttribute('data-ready', 'yes');
    await expect(body).toHaveCSS('background-color', 'rgb(255, 255, 0)');
    await expect(body).toHaveCSS('color', 'rgb(0, 0, 255)');
    await expect(page.locator('link[rel=stylesheet]')).toHaveCount(1);
  } finally {
    if (server.exitCode === null && server.kill()) await once(server, 'close');
    await rm(dir, { recursive: true, force: true });
  }
});
