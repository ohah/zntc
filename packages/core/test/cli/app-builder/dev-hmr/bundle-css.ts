import { Script } from 'node:vm';

import { describe, expect, test } from '../helpers';
import { type DevApp, withDevApp } from './dev-app';

const BUNDLE = '/__zntc_bundle.css';
const page = (head = '') =>
  `<!doctype html><html><head>${head}</head><body><script type="module" src="/src/main.js"></script></body></html>`;
const links = (html: string) => [...html.matchAll(/<link[^>]*href="([^"]*)"/g)].map((m) => m[1]);
const order = (css: string) => [...css.matchAll(/^\.([\w-]+) ?\{/gm)].map((m) => m[1]);

// Marks every rule once per run, so skipped and repeated processing both show.
const POSTCSS = {
  'postcss.config.mjs': `export default { plugins: [{ postcssPlugin: 'mark', Rule(rule) {
    if (rule.marked) return;
    rule.marked = true;
    rule.append({ prop: '--processed', value: '1' });
  } }] };`,
};
const KINDS: Record<string, Record<string, string>> = {
  plain: {},
  PostCSS: POSTCSS,
  Sass: { 'src/unused.scss': '$c: red; .unused-sass { color: $c }' },
};

describe('CLI: Vite-style app builder > dev HMR > stylesheet of the bundle', () => {
  for (const [kind, extra] of Object.entries(KINDS)) {
    test(`${kind}: everything the scripts import reaches the page, in order`, async () => {
      await withDevApp(
        {
          ...extra,
          'index.html': page(),
          'src/main.js': `import "lib/theme.css"; import "hoisted/base.css";
import "../../shared/outside.css"; import "./own.css"; import("./later.js");`,
          'src/own.css': '@import "./part.css";\n.own {background:url(./own.svg)}',
          'src/part.css': '.part {color:red}',
          'src/own.svg': '<svg>OWN</svg>',
          'src/later.js': 'import "./later.css";',
          'src/later.css': '.later {color:red}',
          'src/unused.css': '.unused {color:red}',
          'node_modules/lib/package.json': '{"name":"lib"}',
          'node_modules/lib/theme.css': '@import "./deep.css";\n.theme {background:url(./lib.svg)}',
          'node_modules/lib/deep.css': '.deep {color:red}',
          'node_modules/lib/lib.svg': '<svg>LIB</svg>',
          '../node_modules/hoisted/package.json': '{"name":"hoisted"}',
          '../node_modules/hoisted/base.css': '.base {color:red}',
          '../shared/outside.css': '.outside {color:red}',
        },
        async (app) => {
          expect(links(await app.get('/'))).toEqual([BUNDLE]);
          const css = await app.waitFor(BUNDLE, '.later');
          expect(order(css)).toEqual(['deep', 'theme', 'base', 'outside', 'part', 'own', 'later']);
          // A relative address would be looked up next to the bundle.
          expect(css).not.toMatch(/url\(["']?\.\//);
        },
      );
    }, 20000);
  }

  const imported = 'import "lib/theme.css"; import "./own.css"; import "./look.scss";';
  const EDITED = {
    'index.html': page(),
    'src/main.js': imported,
    'src/own.css': '.own {color:red}',
    'src/look.scss': '$c: red; .look { color: $c }',
    'node_modules/lib/package.json': '{"name":"lib"}',
    'node_modules/lib/theme.css': '.theme {color:red}',
  };
  const editing = async (app: DevApp, path: string, source: (mark: string) => string) => {
    const message = await app.edit((n) => app.put(path, source(`mark${n}`)), 'css-update');
    expect(message?.href).toBe(BUNDLE);
    return app.waitFor(BUNDLE, 'mark');
  };
  for (const [kind, extra] of Object.entries({ plain: {}, PostCSS: POSTCSS })) {
    test(`${kind}: edits replace the stylesheet without a reload`, async () => {
      await withDevApp({ ...EDITED, ...extra }, async (app) => {
        await app.waitFor(BUNDLE, '.look');
        const own = await editing(app, 'src/own.css', (m) => `.own {--${m}:1}`);
        // The first version shown is already the processed one.
        expect(own.split('--processed').length - 1).toBe(kind === 'PostCSS' ? 2 : 0);
        await app.waitFor('/src/own.css', 'mark');
        await editing(app, 'node_modules/lib/theme.css', (m) => `.theme {--${m}:1}`);
        const sass = (m: string) => `$c: red; .look { --${m}: #{$c} }`;
        if (kind === 'plain') await editing(app, 'src/look.scss', sass);
        else await app.edit((n) => app.put('src/look.scss', sass(`mark${n}`)), 'full-reload');
      });
    }, 25000);
  }

  for (const lazy of [false, true]) {
    const mode = lazy ? 'lazy' : 'plain';
    const href = lazy ? '/__zntc_bundle-main.css' : BUNDLE;
    const args = lazy ? ['--lazy'] : [];
    test(`${mode}: adding the first CSS rule and clearing the last preserve the page`, async () => {
      await withDevApp(
        {
          'index.html': page(),
          'src/main.js': 'import "./own.css";',
          'src/own.css': '',
        },
        async (app) => {
          expect(links(await app.get('/'))).toEqual([href]);
          expect(await app.get(href)).toBe('');
          for (const text of ['.one {color:red}', '', '.two {color:blue}']) {
            const message = await app.edit(() => app.put('src/own.css', text), 'css-update');
            expect(message?.href).toBe(href);
            expect((await app.get(href)).trim()).toBe(text);
            expect(links(await app.get('/'))).toEqual([href]);
          }
        },
        { args },
      );
    }, 25000);

    test(`${mode}: the first stylesheet import adds the link and the last one removes it`, async () => {
      const files = { 'index.html': page(), 'src/main.js': '', 'src/own.css': '.own {color:red}' };
      await withDevApp(
        files,
        async (app) => {
          expect(links(await app.get('/'))).toEqual([]);
          await app.edit(
            (n) => app.put('src/main.js', `import "./own.css"; console.log(${n});`),
            'full-reload',
          );
          await app.waitFor(href, '.own');
          expect(links(await app.get('/'))).toEqual([href]);
          await app.edit((n) => app.put('src/main.js', `console.log(-${n});`), 'full-reload');
          expect(links(await app.get('/'))).toEqual([]);
        },
        { args },
      );
    }, 25000);
  }

  test('--lazy: a chunk brings its own stylesheet with the first request', async () => {
    const files = {
      'index.html': page(),
      'src/main.js': 'import "./own.css"; globalThis.open = () => import("./later.js");',
      'src/own.css': '.own {color:red}',
      'src/later.js': 'import "./later.css"; console.log("LATER");',
      'src/later.css': '.later {color:red}',
    };
    await withDevApp(
      files,
      async (app) => {
        const bundle = await app.waitFor('/bundle.js', 'load_chunk("');
        const chunk = await app.get(`/${/load_chunk\("([^"]+)"/.exec(bundle)?.[1]}`);
        // It is loaded as a classic script, where `import.meta` is a syntax error.
        expect(() => new Script(chunk)).not.toThrow();
        const css = await app.get(`/${/__zntc_bundle[\w-]*\.css/.exec(chunk)?.[0]}`);
        expect(order(css)).toEqual(['later']);
      },
      { args: ['--lazy'] },
    );
  }, 20000);

  test('a stylesheet named like the entry keeps its own address', async () => {
    const files = {
      'index.html': page('<link rel="stylesheet" href="/main.css">').replace('/src/', '/'),
      'main.js': 'import "./other.css";',
      'main.css': '.linked {color:red}',
      'other.css': '.imported {color:red}',
    };
    await withDevApp(files, async (app) => {
      expect(links(await app.get('/'))).toEqual(['/main.css', BUNDLE]);
      expect(order(await app.get('/main.css'))).toEqual(['linked']);
      expect(order(await app.get(BUNDLE))).toEqual(['imported']);
      const message = await app.edit(
        (n) => app.put('main.css', `.linked {--n:${n}}`),
        'css-update',
      );
      expect(message?.href).toBe('/main.css');
    });
  }, 20000);
});
