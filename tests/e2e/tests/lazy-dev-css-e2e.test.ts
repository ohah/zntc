import { test, expect, type Page } from '@playwright/test';
import { findFreePort, waitForServer } from '@zntc/test-helpers';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp, readdir, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';

const CLI = resolve(__dirname, '../../../packages/core/bin/zntc.mjs');

test('lazy dev keeps the entry cascade and loads a route stylesheet without reloading', async ({
  page,
}) => {
  await checkLazyStyles(page, false);
});

test('lazy dev can publish a first visit and an entry CSS edit in the same build', async ({
  page,
}) => {
  await checkLazyStyles(page, true);
});

async function checkLazyStyles(page: Page, editDuringLoad: boolean) {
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
  await put(
    'main.js',
    `import "./own.css";
     document.body.dataset.ready = "yes";
     document.body.onclick = () => import("./later.js");`,
  );
  await put('own.css', 'body { color: red; background: yellow }');
  await put('later.js', 'import "./later.css"; document.body.dataset.visited = "yes";');
  await put('later.css', 'body { background: green }');
  const server = spawn(process.execPath, [
    CLI,
    'dev',
    dir,
    '--port',
    String(port),
    '--lazy',
    ...(editDuringLoad ? ['--watch-delay=320'] : []),
  ]);
  try {
    await waitForServer(port);
    await page.goto(`http://localhost:${port}/`);
    const body = page.locator('body');
    await expect(body).toHaveAttribute('data-ready', 'yes');
    await expect(body).toHaveCSS('background-color', 'rgb(255, 255, 0)');
    await expect(body).toHaveCSS('color', 'rgb(0, 0, 255)');
    await expect(page.locator('link[rel=stylesheet]')).toHaveCount(1);

    // Loading the route gives the watcher a new stylesheet. Only the chunk needs to load it.
    await body.evaluate((el) => el.setAttribute('data-state', 'keep'));
    const requested = page.waitForRequest(/later-[0-9a-f]{8}\.js$/);
    await body.dispatchEvent('click');
    await requested;
    if (editDuringLoad) {
      await put('own.css', 'body { color: red; background: yellow; padding-left: 7px }');
      await expect(body).toHaveCSS('padding-left', '7px');
    }
    await expect(body).toHaveAttribute('data-visited', 'yes');
    await expect(body).toHaveCSS('background-color', 'rgb(0, 128, 0)');
    await expect(body).toHaveAttribute('data-state', 'keep');
    await expect
      .poll(async () =>
        (await readdir(join(dir, '.zntc-dev'))).some((f) => /^later-.*\.js$/.test(f)),
      )
      .toBe(true);
    // A real edit still updates the route stylesheet, with the very same document open.
    await put('later.css', 'body { background: orange }');
    await expect(body).toHaveCSS('background-color', 'rgb(255, 165, 0)');
    await expect(body).toHaveAttribute('data-visited', 'yes');
    await expect(page.locator('link[rel=stylesheet]')).toHaveCount(2);

    // Another tab has not loaded this route. It should neither get its styles
    // in the HTML nor have to reload when an update for that link arrives.
    const other = await page.context().newPage();
    await other.goto(`http://localhost:${port}/`);
    const home = other.locator('body');
    await expect(home).toHaveAttribute('data-ready', 'yes');
    await expect(home).toHaveCSS('background-color', 'rgb(255, 255, 0)');
    if (editDuringLoad) await expect(home).toHaveCSS('padding-left', '7px');
    await expect(other.locator('link[rel=stylesheet]')).toHaveCount(1);
    await home.evaluate((el) => el.setAttribute('data-state', 'keep'));
    await put('later.css', 'body { background: purple }');
    await expect(body).toHaveCSS('background-color', 'rgb(128, 0, 128)');
    await put('own.css', 'body { color: red; background: silver }');
    await expect(home).toHaveCSS('background-color', 'rgb(192, 192, 192)');
    await expect(home).toHaveAttribute('data-state', 'keep');
    await expect(body).toHaveCSS('background-color', 'rgb(128, 0, 128)');
    await expect(body).toHaveAttribute('data-visited', 'yes');
  } finally {
    if (server.exitCode === null && server.kill()) await once(server, 'close');
    await rm(dir, { recursive: true, force: true });
  }
}
