// Opens what was built in Chromium, and says when a page shows a change.
import * as fs from 'node:fs';
import { createServer } from 'node:http';
import { createRequire } from 'node:module';
import { extname, join, normalize } from 'node:path';

let browser;
export async function openBrowser(dir) {
  const { chromium } = createRequire(join(dir, 'package.json'))('playwright-core');
  browser ??= await chromium.launch();
  return browser;
}
export async function closeBrowser() {
  await browser?.close();
  browser = undefined;
}

const TYPES = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'text/javascript',
  '.mjs': 'text/javascript',
  '.css': 'text/css',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
  '.json': 'application/json',
  '.map': 'application/json',
};

/** A plain server for the output of a build. Nothing is answered for a file that is not there. */
async function serve(folder) {
  const server = createServer((request, response) => {
    const path = decodeURIComponent(new URL(request.url, 'http://x').pathname);
    // The address of a route, not of a file, gets the page.
    const wanted = join(folder, normalize(path));
    const file = extname(path) ? wanted : join(folder, 'index.html');
    if (!file.startsWith(folder) || !fs.existsSync(file) || !fs.statSync(file).isFile())
      return response.writeHead(404).end();
    response.writeHead(200, { 'content-type': TYPES[extname(file)] ?? 'application/octet-stream' });
    fs.createReadStream(file).pipe(response);
  });
  await new Promise((done) => server.listen(0, '127.0.0.1', done));
  return { url: `http://127.0.0.1:${server.address().port}/`, close: () => server.close() };
}

/** Collects what goes wrong in a page. */
function watchErrors(page) {
  const errors = [];
  const add = (text) => errors.push(String(text).split('\n')[0].slice(0, 300));
  page.on('pageerror', (error) => add(error));
  page.on('console', (message) => message.type() === 'error' && add(message.text()));
  page.on('requestfailed', (request) => add(`failed: ${new URL(request.url()).pathname}`));
  page.on('response', (response) => {
    if (response.status() >= 400 && !response.url().endsWith('/favicon.ico'))
      add(`${response.status()}: ${new URL(response.url()).pathname}`);
  });
  return errors;
}

/** What is wrong with a built application, or null. */
export async function checkBuild(dir, folder, pages, timeout = 60_000) {
  const server = await serve(folder);
  const context = await (await openBrowser(dir)).newContext();
  try {
    for (const { path = '', ready } of pages) {
      const page = await context.newPage();
      const errors = watchErrors(page);
      await page.goto(server.url + path, { waitUntil: 'load', timeout });
      const shown = await page
        .waitForFunction(ready, undefined, { timeout: errors.length ? 2000 : timeout / 4 })
        .then(
          () => true,
          () => false,
        );
      if (errors.length) return `/${path}: ${errors[0]}`;
      if (!shown) return `/${path}: the page does not show what it should`;
      await page.close();
    }
    return null;
  } catch (error) {
    return String(error.message).split('\n')[0];
  } finally {
    await context.close();
    server.close();
  }
}

/**
 * Runs in the page: tells when it is ready, and each new value of the `data-bench` attribute and of
 * the `--bench` property. It starts again when the page is loaded again.
 */
function report(ready) {
  const now = () => performance.timeOrigin + performance.now();
  const seen = {};
  const tell = (what, value) => {
    if (value === undefined || value === '' || seen[what] === value) return;
    seen[what] = value;
    globalThis.__benchSeen(what, value, now());
  };
  const look = () => {
    if (!document.documentElement) return;
    try {
      // eslint-disable-next-line no-eval
      if (!seen.ready && eval(ready)) tell('ready', 'yes');
    } catch {}
    tell('component', document.querySelector('[data-bench]')?.dataset.bench);
    const style = getComputedStyle(document.documentElement);
    tell('css', style.getPropertyValue('--bench').trim());
  };
  new MutationObserver(look).observe(document, {
    subtree: true,
    childList: true,
    attributes: true,
    characterData: true,
  });
  setInterval(look, 4);
}

/** A page of a development server. `next(what, value)` ends at the time when the page shows it. */
export async function openDevPage(dir, ready) {
  const context = await (await openBrowser(dir)).newContext();
  const page = await context.newPage();
  const errors = watchErrors(page);
  const waiting = new Map();
  const known = new Map();
  await page.exposeFunction('__benchSeen', (what, value, at) => {
    const key = `${what}=${value}`;
    known.set(key, at);
    waiting.get(key)?.(at);
  });
  await page.addInitScript(report, ready);
  return {
    page,
    errors,
    next: (what, value, limit) =>
      new Promise((done, fail) => {
        const key = `${what}=${value}`;
        if (known.has(key)) return done(known.get(key));
        const timer = setTimeout(
          () =>
            fail(new Error(`no ${what} in the page after ${limit / 1000} s: ${errors[0] ?? ''}`)),
          limit,
        );
        waiting.set(key, (at) => {
          clearTimeout(timer);
          done(at);
        });
      }),
    /** How far the clock of the page is ahead of the one here, in ms. Saves of a few ms need that. */
    async ahead() {
      const now = () => performance.timeOrigin + performance.now();
      let best = { trip: Infinity, ahead: 0 };
      for (let i = 0; i < 20; i++) {
        const before = now();
        const there = await page.evaluate(() => performance.timeOrigin + performance.now());
        const trip = now() - before;
        if (trip < best.trip) best = { trip, ahead: there - before - trip / 2 };
      }
      return best.ahead;
    },
    close: () => context.close(),
  };
}
