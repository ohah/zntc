import { describe, expect, test } from '../helpers';
import { withDevApp } from './dev-app';

const page = (title: string, entry = 'main.js') =>
  `<!doctype html><html><head><title>${title}</title></head><body><img src="./img/logo.svg">` +
  `<script type="module" src="/src/${entry}"></script></body></html>`;
const links = (html: string) => [...html.matchAll(/<link[^>]*href="([^"]*)"/g)].map((m) => m[1]);
const FILES = {
  'index.html': page('OLD'),
  'src/main.js': 'import "./a.css"; import "./b.css"; console.log("MAIN_OLD");',
  'src/a.css': '.a{color:red}',
  'src/b.css': '.b{color:red}',
  'img/logo.svg': '<svg id="LOGO_OLD"/>',
  'public/robots.txt': 'ROBOTS_OLD',
  'public/worker.js': '"WORKER_OLD"',
};

describe('CLI: Vite-style app builder > dev HMR > page updates', () => {
  test('an HTML edit is served and keeps the injected stylesheet link', async () => {
    await withDevApp(FILES, async (app) => {
      const before = await app.waitFor('/', 'OLD');
      expect(links(before)).toEqual(['/__zntc_bundle.css']);
      await app.edit((n) => app.put('index.html', page(`NEW${n}`)), 'full-reload');
      const after = await app.waitFor('/', 'NEW');
      expect(after.replace(/NEW\d+/, 'OLD')).toBe(before);
    });
  }, 20000);

  test('edits to public files and images used by the page are served', async () => {
    await withDevApp(FILES, async (app) => {
      const logo = /<img src="([^"]*)"/.exec(await app.waitFor('/', 'OLD'))?.[1] ?? '';
      await app.waitFor(logo, 'LOGO_OLD');
      await app.edit((n) => app.put('public/robots.txt', `ROBOTS_NEW${n}`), 'full-reload');
      await app.waitFor('/robots.txt', 'ROBOTS_NEW');
      await app.edit((n) => app.put('public/worker.js', `"WORKER_NEW${n}"`), 'full-reload');
      await app.waitFor('/worker.js', 'WORKER_NEW');
      await app.edit((n) => app.put('img/logo.svg', `<svg id="LOGO_NEW${n}"/>`), 'full-reload');
      await app.waitFor(logo, 'LOGO_NEW');
    });
  }, 20000);

  test('deleted public files are no longer served', async () => {
    const files = {
      ...FILES,
      'public/docs/guide.txt': 'GUIDE',
      // Left behind by an earlier session.
      '.zntc-dev/earlier.txt': 'EARLIER',
    };
    await withDevApp(files, async (app) => {
      expect(await app.get('/earlier.txt')).not.toContain('EARLIER');
      await app.waitFor('/docs/guide.txt', 'GUIDE');
      await app.edit((n) => {
        app.put('public/robots.txt', `ROBOTS${n}`);
        app.remove('public/robots.txt');
      }, 'full-reload');
      await app.waitFor('/robots.txt', 'Not Found');
      await app.edit((n) => {
        app.put('public/docs/guide.txt', `GUIDE${n}`);
        app.remove('public/docs');
      }, 'full-reload');
      await app.waitFor('/docs/guide.txt', 'Not Found');
      await app.waitFor('/worker.js', 'WORKER_OLD');
    });
  }, 20000);

  test('classic scripts are served as they are and refreshed', async () => {
    const files = {
      ...FILES,
      'index.html': page('OLD').replace(
        '<body>',
        '<body><script src="./vendor/legacy.js?v=1"></script><script src="./later.js"></script>',
      ),
      'vendor/legacy.js': 'LEGACY_OLD',
    };
    await withDevApp(files, async (app) => {
      expect(await app.waitFor('/', 'OLD')).toContain('src="/legacy.js?v=1"');
      await app.waitFor('/legacy.js', 'LEGACY_OLD');
      await app.edit((n) => app.put('vendor/legacy.js', `LEGACY_NEW${n}`), 'full-reload');
      await app.waitFor('/legacy.js', 'LEGACY_NEW');
      await app.edit((n) => app.put('later.js', `LATER${n}`), 'full-reload');
      await app.waitFor('/later.js', 'LATER');
    });
  }, 20000);

  test('the address of a directory does not stop the server', async () => {
    await withDevApp({ ...FILES, 'public/docs/guide.txt': 'GUIDE' }, async (app) => {
      expect(await app.get('/docs')).toBe('Not Found');
      expect(await app.get('/docs/')).toBe('Not Found');
      await app.waitFor('/docs/guide.txt', 'GUIDE');
    });
  });

  test('a page without a script keeps the last good one until it is repaired', async () => {
    await withDevApp(FILES, async (app) => {
      await app.waitFor('/', 'OLD');
      await app.edit((n) => app.put('index.html', `<title>BROKEN${n}</title>`), 'error');
      expect(await app.get('/')).toContain('OLD');
      await app.edit((n) => app.put('index.html', page(`REPAIRED${n}`)), 'full-reload');
      await app.waitFor('/', 'REPAIRED');
    });
  }, 20000);

  test('naming another entry script rebuilds and watches that script', async () => {
    const files = { ...FILES, 'src/other.js': 'console.log("OTHER_OLD");' };
    await withDevApp(files, async (app) => {
      await app.waitFor('/bundle.js', 'MAIN_OLD');
      await app.edit((n) => app.put('index.html', page(`NEW${n}`, 'other.js')), 'full-reload');
      const bundle = await app.waitFor('/bundle.js', 'OTHER_OLD');
      expect(bundle).not.toContain('MAIN_OLD');
      expect(links(await app.get('/'))).toEqual([]);
      await app.edit((n) => app.put('src/other.js', `console.log("OTHER_NEW${n}");`), 'update');
      await app.waitFor('/bundle.js', 'OTHER_NEW');
    });
  }, 20000);

  test('stylesheets are served once a script that was broken at startup is fixed', async () => {
    const files = { ...FILES, 'src/main.js': 'import "./a.css"; const = ;' };
    await withDevApp(files, async (app) => {
      await app.edit(
        (n) => app.put('src/main.js', `import "./a.css"; console.log("FIXED${n}");`),
        'full-reload',
      );
      await app.waitFor('/bundle.js', 'FIXED');
      await app.waitFor('/__zntc_bundle.css', '.a{color:red}');
      expect(links(await app.get('/'))).toEqual(['/__zntc_bundle.css']);
    });
  }, 20000);

  test('the first Sass file of a running app does not detach its scripts', async () => {
    await withDevApp(FILES, async (app) => {
      await app.waitFor('/bundle.js', 'MAIN_OLD');
      await app.edit(
        (n) => app.put('src/late.scss', `$c: red; .late${n}{color:$c}`),
        'full-reload',
      );
      const source = (mark: string) => `import "./late.scss"; console.log("${mark}");`;
      await app.edit((n) => app.put('src/main.js', source(`MAIN_NEW${n}`)), 'full-reload');
      await app.waitFor('/bundle.js', 'MAIN_NEW');
      await app.waitFor('/src/late.css', 'color: red');
      await app.edit((n) => app.put('src/main.js', source(`MAIN_LAST${n}`)), 'update');
      await app.waitFor('/bundle.js', 'MAIN_LAST');
    });
  }, 25000);
});
