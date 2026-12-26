import { expect, test, type Page } from '@playwright/test';
import { spawnSync } from 'node:child_process';
import { mkdir, mkdtemp, readdir, readFile, rm, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { dirname, extname, join, resolve } from 'node:path';

/**
 * Style sheets of lazy pages in a split build, in a real browser: which ones are loaded when, how
 * often, and whether the rules apply in the order of the imports, however the pages are opened.
 */
const ZNTC_BIN = resolve(__dirname, '../../../zig-out/bin/zntc');
const ZNTC_JS_CLI = resolve(__dirname, '../../../packages/core/bin/zntc.mjs');

const HEAD = '<meta charset="utf-8" />';
const BODY = '<p class="button">button</p><p class="text">text</p>';
const FILES: Record<string, string> = {
  'index.html': `<!doctype html><html><head>${HEAD}</head><body>${BODY}<script type="module" src="/src/main.js"></script></body></html>`,
  // The own rules come after those of the button, which a lazy page uses, too.
  'src/main.js': `
    import { button } from './button.js';
    import './main.css';
    const pages = {
      a: () => import('./a.js'),
      b: () => import('./b.js'),
      c: () => import('./c.js'),
    };
    const color = (selector) => getComputedStyle(document.querySelector(selector)).color;
    window.show = async (page) => {
      const { name } = await pages[page]();
      return [name, color('.text')];
    };
    window.color = color;
    window.started = button;
  `,
  'src/button.js': `import './button.css'; export const button = 'button';`,
  'src/button.css': '.button { color: rgb(1, 1, 1); }',
  'src/main.css': '.button { color: rgb(2, 2, 2); } .text { color: rgb(0, 0, 0); }',
  'src/first.js': `import './first.css'; export const first = 1;`,
  'src/first.css': '.text { color: rgb(11, 11, 11); }',
  'src/second.js': `import './second.css'; export const second = 2;`,
  'src/second.css': '.text { color: rgb(22, 22, 22); }',
  'src/a.js': `import { first } from './first.js'; import { button } from './button.js'; import './a.css'; export const name = 'a' + first + button;`,
  'src/a.css': 'body { --page: a; }',
  // Both shared sheets, in this order: the second one wins.
  'src/b.js': `import { first } from './first.js'; import { second } from './second.js'; import './b.css'; export const name = 'b' + first + second;`,
  'src/b.css': 'body { --page: b; }',
  'src/c.js': `import { second } from './second.js'; import './c.css'; export const name = 'c' + second;`,
  'src/c.css': 'body { --page: c; }',
};
const FIRST = 'rgb(11, 11, 11)';
const SECOND = 'rgb(22, 22, 22)';

let root: string;
test.beforeEach(async () => {
  root = await mkdtemp(join(tmpdir(), 'zntc-css-lazy-'));
  for (const [name, text] of Object.entries(FILES)) {
    await mkdir(dirname(join(root, name)), { recursive: true });
    await writeFile(join(root, name), text);
  }
});
test.afterEach(() => rm(root, { recursive: true, force: true }));

function run(program: string, args: string[]) {
  const { status, stderr } = spawnSync(program, args, { cwd: root, encoding: 'utf8' });
  expect(status, stderr).toBe(0);
}
const buildApp = (...args: string[]) => run(ZNTC_BIN, ['build', '.', '--outdir', 'dist', ...args]);
/** Only the npm CLI has --css-names. */
const bundle = (...args: string[]) =>
  run('node', [
    ZNTC_JS_CLI,
    'bundle',
    'src/main.js',
    '--splitting',
    '--format=esm',
    '--platform=browser',
    '--outdir',
    'dist',
    ...args,
  ]);

const TYPES: Record<string, string> = {
  '.html': 'text/html',
  '.js': 'text/javascript',
  '.css': 'text/css',
};
interface Site {
  url: string;
  /** The style sheets that were asked for, without their hash. */
  sheets: string[];
  /** These answer with an error. */
  broken: Set<string>;
}
/** Serves `dist` below `base`. Style sheets are slow, so that nobody can forget to wait for them. */
async function withSite(
  run: (site: Site) => Promise<void>,
  { base = '/', headers = {} }: { base?: string; headers?: Record<string, string> } = {},
) {
  const site: Site = { url: '', sheets: [], broken: new Set() };
  const server = createServer(async (request, response) => {
    const path = decodeURIComponent(new URL(request.url!, 'http://x').pathname);
    if (!path.startsWith(base)) return response.writeHead(404).end();
    const file = path.slice(base.length) || 'index.html';
    if (file.endsWith('.css')) {
      site.sheets.push(file);
      await new Promise((done) => setTimeout(done, 150));
      if (site.broken.has(file)) return response.writeHead(500).end();
    }
    const text = await readFile(join(root, 'dist', file)).catch(() => null);
    if (text === null) return response.writeHead(404).end();
    const type = TYPES[extname(file)] ?? 'text/plain';
    response.writeHead(200, { 'content-type': type, 'cache-control': 'no-store', ...headers });
    response.end(text);
  });
  await new Promise<void>((done) => server.listen(0, '127.0.0.1', done));
  const { port } = server.address() as { port: number };
  site.url = `http://127.0.0.1:${port}${base}`;
  try {
    await run(site);
  } finally {
    server.closeAllConnections();
    server.close();
  }
}

/** Opens the page and collects what goes wrong in it. */
async function open(page: Page, url: string) {
  const errors: string[] = [];
  page.on('pageerror', (error) => errors.push(error.message));
  await page.goto(url);
  await page.waitForFunction(() => (window as any).started);
  return errors;
}
const show = (page: Page, name: string): Promise<[string, string]> =>
  page.evaluate((each) => (window as any).show(each), name);
const color = (page: Page, selector: string): Promise<string> =>
  page.evaluate((each) => (window as any).color(each), selector);

/** The output name of the sheet with this rule. */
async function sheetWith(rule: string) {
  for (const name of await readdir(join(root, 'dist'), { recursive: true })) {
    if (name.endsWith('.css') && (await readFile(join(root, 'dist', name), 'utf8')).includes(rule))
      return name;
  }
  throw new Error(`no sheet with ${rule}`);
}
const sheets = async () => ({
  button: await sheetWith('1, 1, 1'),
  main: await sheetWith('0, 0, 0'),
  first: await sheetWith('11, 11, 11'),
  second: await sheetWith('22, 22, 22'),
  a: await sheetWith('--page: a'),
  b: await sheetWith('--page: b'),
  c: await sheetWith('--page: c'),
});

test('the page only links what it needs at the start, in the order of the imports', async ({
  page,
}) => {
  buildApp();
  const names = await sheets();
  await withSite(async (site) => {
    expect(await open(page, site.url)).toEqual([]);
    expect(site.sheets.sort()).toEqual([names.button, names.main].sort());
    expect(await color(page, '.button')).toBe('rgb(2, 2, 2)');
    expect(await color(page, '.text')).toBe('rgb(0, 0, 0)');
  });
});

for (const [order, last, wanted] of [
  ['a', 'a1button', FIRST],
  ['b', 'b12', SECOND],
  // The first shared sheet comes last, but its rules belong in front of the second one.
  ['cb', 'b12', SECOND],
  ['acb', 'b12', SECOND],
  ['bacb', 'b12', SECOND],
] as const) {
  test(`import() waits for the sheets, and none is loaded twice: ${order}`, async ({ page }) => {
    buildApp('--minify');
    await withSite(async (site) => {
      const errors = await open(page, site.url);
      let shown;
      for (const name of order) shown = await show(page, name);
      // Read right after import() has ended.
      expect(shown).toEqual([last, wanted]);
      expect(await color(page, '.button')).toBe('rgb(2, 2, 2)');
      expect(new Set(site.sheets).size).toBe(site.sheets.length);
      expect(errors).toEqual([]);
    });
  });
}

test('a page that is opened twice at the same time asks for each sheet once', async ({ page }) => {
  buildApp();
  await withSite(async (site) => {
    await open(page, site.url);
    const shown = await page.evaluate(() =>
      Promise.all(['b', 'b', 'c'].map((name) => (window as any).show(name))),
    );
    expect(shown.map(([name]) => name)).toEqual(['b12', 'b12', 'c2']);
    expect(shown[1][1]).toBe(SECOND);
    expect(new Set(site.sheets).size).toBe(site.sheets.length);
  });
});

test('a sheet that fails does not stop the page, and is asked for again', async ({ page }) => {
  buildApp();
  const { second } = await sheets();
  await withSite(async (site) => {
    const errors = await open(page, site.url);
    site.broken.add(second);
    expect(await show(page, 'b')).toEqual(['b12', FIRST]);
    site.broken.clear();
    expect(await show(page, 'b')).toEqual(['b12', SECOND]);
    expect(site.sheets.filter((name) => name === second)).toHaveLength(2);
    expect(errors).toEqual([]);
  });
});

test('a base URL', async ({ page }) => {
  buildApp('--base', '/deep/app/');
  await withSite(
    async (site) => {
      const errors = await open(page, site.url);
      expect(await show(page, 'b')).toEqual(['b12', SECOND]);
      expect(new Set(site.sheets).size).toBe(site.sheets.length);
      expect(errors).toEqual([]);
    },
    { base: '/deep/app/' },
  );
});

for (const [title, base, flags] of [
  [
    'sheets in another folder than the scripts',
    '/',
    ['--entry-names=js/[name]', '--chunk-names=js/[name]-[hash]', '--css-names=css/[name]'],
  ],
  ['a public path', '/static/', ['--entry-names=[name]', '--public-path=/static/']],
] as const) {
  test(`a page that somebody wrote by hand: ${title}`, async ({ page }) => {
    bundle(...flags);
    const { main } = await sheets();
    const script = flags[0].includes('js/') ? 'js/main.js' : 'main.js';
    // It only knows the sheet of the entry. The one of the button belongs in front of it.
    await writeFile(
      join(root, 'dist/index.html'),
      `<!doctype html><html><head>${HEAD}<link rel="stylesheet" href="./${main}" /></head><body>${BODY}<script type="module" src="./${script}"></script></body></html>`,
    );
    await withSite(
      async (site) => {
        const errors = await open(page, site.url);
        expect(await show(page, 'c')).toEqual(['c2', SECOND]);
        expect(await show(page, 'b')).toEqual(['b12', SECOND]);
        expect(await color(page, '.button')).toBe('rgb(2, 2, 2)');
        expect(new Set(site.sheets).size).toBe(site.sheets.length);
        expect(errors).toEqual([]);
      },
      { base },
    );
  });
}

test('a Content-Security-Policy with a nonce', async ({ page }) => {
  const nonce = 'bmljZQ==';
  await writeFile(
    join(root, 'index.html'),
    `<!doctype html><html><head>${HEAD}<script nonce="${nonce}">globalThis.__zntc_nonce = "${nonce}";</script></head><body>${BODY}<script type="module" nonce="${nonce}" src="/src/main.js"></script></body></html>`,
  );
  buildApp();
  const policy = `script-src 'nonce-${nonce}' 'strict-dynamic' 'unsafe-eval'; style-src 'nonce-${nonce}'`;
  await withSite(
    async (site) => {
      await open(page, site.url);
      expect(await show(page, 'b')).toEqual(['b12', SECOND]);
    },
    { headers: { 'content-security-policy': policy } },
  );
});

test('a preloaded sheet still has to be applied', async ({ page }) => {
  buildApp();
  const { second } = await sheets();
  const file = join(root, 'dist/index.html');
  const html = await readFile(file, 'utf8');
  const links = `<link rel="preload" as="style" href="/${second}" /><link rel="prefetch" href="/${second}" />`;
  await writeFile(file, html.replace('</head>', `${links}</head>`));
  await withSite(async (site) => {
    const errors = await open(page, site.url);
    expect(await show(page, 'c')).toEqual(['c2', SECOND]);
    expect(errors).toEqual([]);
  });
});

test('a page of the last build keeps its own files beside the new ones', async ({ page }) => {
  const index = join(root, 'dist/index.html');
  buildApp();
  const before = await readdir(join(root, 'dist'));
  await writeFile(join(root, 'dist/old.html'), await readFile(index, 'utf8'));
  // Only sheets change: the one of the entry, and one of a lazy page.
  await writeFile(join(root, 'src/main.css'), '.text { color: rgb(3, 3, 3); }');
  await writeFile(join(root, 'src/second.css'), '.text { color: rgb(33, 33, 33); }');
  buildApp();
  const added = (await readdir(join(root, 'dist'))).filter((name) => !before.includes(name));
  // The entry names the sheet of the lazy page. No other script changes.
  const names = added.map((name) => name.replace(/-[0-9a-f]{8}\./, '.')).sort();
  expect(names.filter((name) => name.endsWith('.js'))).toEqual(['main.js']);
  expect(names.filter((name) => name.endsWith('.css'))).toHaveLength(2);

  await withSite(async (site) => {
    for (const [name, start, lazy] of [
      ['old.html', 'rgb(0, 0, 0)', SECOND],
      ['', 'rgb(3, 3, 3)', 'rgb(33, 33, 33)'],
    ]) {
      const errors = await open(page, site.url + name);
      expect(await color(page, '.text')).toBe(start);
      expect(await show(page, 'c')).toEqual(['c2', lazy]);
      expect(errors).toEqual([]);
    }
  });
});
