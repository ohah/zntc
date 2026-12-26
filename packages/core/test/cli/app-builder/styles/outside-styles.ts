import { describe, expect, test } from '../helpers';
import { withDevApp } from '../dev-hmr/dev-app';
import { buildWorkspace } from '../workspace';

const page = (head = '') =>
  `<!doctype html><html><head>${head}</head><body><script type="module" src="/src/main.js"></script></body></html>`;
// Marks every rule once per run, so skipped and repeated processing both show.
const MARK = `export default { plugins: [{ postcssPlugin: 'mark', Rule(rule) {
  if (rule.marked) return;
  rule.marked = true;
  rule.append({ prop: '--processed', value: '1' });
} }] };`;
const count = (text: string, mark: string) => text.split(mark).length - 1;
/** Declarations of the only rule for `name`, which CSS Modules may have scoped. */
const rule = (css: string, name: string) => {
  const rules = [
    ...css.matchAll(new RegExp(`\\.((?:\\w+_)?${name}(?:__[\\w-]+)?)\\s*\\{([^}]*)\\}`, 'g')),
  ];
  expect(rules.map((m) => m[0])).toHaveLength(1);
  return { name: rules[0]![1]!, body: rules[0]![2]! };
};

// A workspace package: installed by a link to its directory next to the app.
const UI_LINK = { 'apps/web/node_modules/@acme/ui': '../../../../packages/ui' };
const UI = {
  'packages/ui/package.json': '{"name":"@acme/ui","main":"src/index.js"}',
  'packages/ui/src/index.js':
    'import styles from "./button.module.scss"; import { chip } from "./chip.module.css"; import "./base.css"; console.log(styles.button, chip);',
  'packages/ui/src/_tokens.scss': '$size: 7px;',
  'packages/ui/src/button.module.scss':
    '@use "./tokens"; .button { padding: tokens.$size; background: url("./icon.svg?a)b") }',
  'packages/ui/src/chip.module.css': '.chip { color: red }',
  'packages/ui/src/base.css': '@import "./nested.css";\n.base { color: red }',
  'packages/ui/src/nested.css': '.nested { color: red }',
  'packages/ui/src/icon.svg': '<svg>ICON</svg>',
};

describe('CLI: Vite-style app builder > stylesheets outside the app', () => {
  test('are processed like those of the app', () => {
    const output = buildWorkspace(
      {
        ...UI,
        'apps/web/index.html': page(),
        'apps/web/postcss.config.mjs': MARK,
        'apps/web/tsconfig.json': '{"compilerOptions":{"paths":{"@shared/*":["../../shared/*"]}}}',
        'apps/web/src/main.js': `import "@acme/ui"; import "../../../shared/plain.css";
import "../../../shared/look.scss"; import "@shared/aliased.scss"; import "./own.css";
import card from "@shared/card.module.css"; console.log(card.card, "keep/this.scss", './and.module.css');`,
        'apps/web/src/own.css': '@import "../../../shared/imported.css";\n.own { color: red }',
        'shared/plain.css': '.plain { color: red }',
        'shared/look.scss': '$c: red; .look { color: $c }',
        'shared/aliased.scss': '$c: red; .aliased { color: $c }',
        'shared/card.module.css': '.card { color: red }',
        'shared/imported.css': '.imported { color: red }',
      },
      { links: UI_LINK },
    );
    for (const name of ['plain', 'look', 'aliased', 'imported', 'own', 'base', 'nested']) {
      expect(count(rule(output, name).body, '--processed')).toBe(1);
    }
    for (const name of ['button', 'chip', 'card']) {
      const scoped = rule(output, name);
      expect(count(scoped.body, '--processed')).toBe(1);
      expect(scoped.name).not.toBe(name);
      expect(output).toMatch(new RegExp(`["']${scoped.name}["']`));
    }
    expect(output).toContain('padding: 7px');
    expect(output).not.toContain('./icon.svg');
    expect(output).toMatch(/<svg|%3Csvg|data:image|icon-\w+\.svg/);
    // Only imports are resolved, not text that looks like one.
    expect(output).toContain('"keep/this.scss", "./and.module.css"');
  });

  test('are in the output when a script loads them with import()', () => {
    const output = buildWorkspace({
      'apps/web/index.html': page(),
      'apps/web/src/main.js':
        'import("../../../shared/look.scss"); import("./own.css"); import("../../../shared/plain.css");',
      'apps/web/src/own.css': '.own { color: red }',
      'shared/look.scss': '$c: red; .look { color: $c }',
      'shared/plain.css': '.plain { color: red }',
    });
    for (const name of ['look', 'own', 'plain']) {
      expect(rule(output, name).body).toContain('color: red');
      expect(output).toMatch(new RegExp(`__zntc_css\\(\\["/${name}[^"]*\\.css"`));
    }
  });

  test('need no stylesheet of the app itself', () => {
    const output = buildWorkspace(
      {
        ...UI,
        'apps/web/index.html': page(),
        'apps/web/src/main.js': 'import "@acme/ui";',
      },
      { links: UI_LINK },
    );
    expect(rule(output, 'button').body).toContain('7px');
    expect(output).toContain(rule(output, 'chip').name + '"');
    expect(rule(output, 'base').body).not.toContain('--processed');
  });

  test('Sass and CSS Modules of installed packages work, and their CSS is used as published', () => {
    const output = buildWorkspace({
      'apps/web/index.html': page(),
      'apps/web/postcss.config.mjs': MARK,
      'apps/web/src/main.js':
        'import "theme/look.scss"; import "theme/plain.css"; import s from "local/a.module.css"; console.log(s.local);',
      'node_modules/theme/package.json': '{"name":"theme"}',
      'node_modules/theme/look.scss': '@use "./vars"; .look { color: vars.$c }',
      'node_modules/theme/_vars.scss': '$c: red;',
      'node_modules/theme/plain.css': '.plain { color: red }',
      'apps/web/node_modules/local/package.json': '{"name":"local"}',
      'apps/web/node_modules/local/a.module.css': '.local { color: red }',
    });
    expect(rule(output, 'look').body).toContain('color: red');
    expect(rule(output, 'plain').body).not.toContain('--processed');
    expect(output).toContain(`"${rule(output, 'local').name}"`);
  });

  test('can be linked by the page', () => {
    const links = [
      '../../shared/look.scss',
      '/src/own.css',
      '/node_modules/theme/theme.scss',
      '/node_modules/@acme/ui/src/base.css',
      '/src/inner.scss',
    ];
    const output = buildWorkspace(
      {
        ...UI,
        'apps/web/index.html': page(
          links.map((href) => `<link rel="stylesheet" href="${href}">`).join('') +
            '<script>window.docs = "guide/look.scss";</script>',
        ),
        'apps/web/postcss.config.mjs': MARK,
        'apps/web/src/main.js': '',
        'apps/web/src/own.css': '@import "../../../shared/part.css" print; .own { color: red }',
        'apps/web/src/inner.scss': '$c: red; .inner { color: $c }',
        'shared/look.scss': '$c: red; .look { color: $c }',
        'shared/part.css': '.part { color: red }',
        'apps/web/node_modules/theme/package.json': '{"name":"theme"}',
        'apps/web/node_modules/theme/theme.scss': '$c: red; .theme { color: $c }',
      },
      { links: UI_LINK },
    );
    expect(output).toMatch(/href="\/look-[0-9a-f]{8}\.css"/);
    // Only links are followed, not text that looks like one.
    expect(output).toContain('window.docs = "guide/look.scss"');
    for (const name of ['look', 'theme', 'base', 'nested', 'inner', 'part']) {
      expect(count(rule(output, name).body, '--processed')).toBe(1);
    }
  });

  test('report their errors by the original name, and nothing is written', () => {
    expect(() =>
      buildWorkspace({
        'apps/web/index.html': page(),
        'apps/web/src/main.js': 'import "../../../shared/broken.scss";',
        'shared/broken.scss': '.a { color: $missing }',
      }),
    ).toThrow(/shared\/broken\.scss/);
  });

  const DEV = {
    'index.html': page(),
    'src/main.js': `import "@acme/ui"; import "../../shared/plain.css"; import "../../shared/look.scss";`,
    '../shared/plain.css': '.plain { color: red }',
    '../shared/_tokens.scss': '$c: red;',
    '../shared/look.scss': '@use "./tokens"; .look { color: tokens.$c }',
    ...Object.fromEntries(
      Object.entries(UI).map(([path, contents]) => [
        path.replace('packages/', '../packages/'),
        contents,
      ]),
    ),
  };
  const DEV_LINK = { links: { 'node_modules/@acme/ui': '../../../packages/ui' } };
  const BUNDLE = '/__zntc_bundle.css';
  for (const [kind, extra] of Object.entries({
    'Sass only': {},
    PostCSS: { 'postcss.config.mjs': MARK },
  })) {
    test(`dev, ${kind}: edits replace them without a reload`, async () => {
      await withDevApp(
        { ...DEV, ...extra },
        async (app) => {
          const processed = kind === 'PostCSS' ? 1 : 0;
          const css = await app.waitFor(BUNDLE, '.look');
          for (const name of ['plain', 'look', 'button', 'chip', 'base', 'nested']) {
            expect(count(rule(css, name).body, '--processed')).toBe(processed);
          }
          const edits: [string, string, (mark: string) => string][] = [
            ['plain', '../shared/plain.css', (mark) => `.plain { content: "${mark}" }`],
            ['look', '../shared/_tokens.scss', (mark) => `$c: "${mark}";`],
            ['nested', '../packages/ui/src/nested.css', (mark) => `.nested { content: "${mark}" }`],
          ];
          for (const [name, path, source] of edits) {
            const message = await app.edit(
              (n) => app.put(path, source(`mark-${name}${n}`)),
              'css-update',
            );
            expect(message?.href).toBe(BUNDLE);
            const next = await app.waitFor(BUNDLE, `mark-${name}`);
            expect(count(rule(next, name).body, '--processed')).toBe(processed);
          }
          // The class names are part of the script.
          app.put(
            '../packages/ui/src/chip.module.css',
            '.chip { color: red } .extra { color: red }',
          );
          await app.waitFor('/bundle.js', 'chip_extra__');
          await app.waitFor(BUNDLE, '.chip_extra__');
        },
        DEV_LINK,
      );
    }, 40000);
  }

  test('dev: the first one is picked up while the app is running, also after an error', async () => {
    const files = {
      'index.html': page(),
      'src/main.js': 'console.log("OLD");',
      '../shared/late.scss': '.late { color: $missing }',
      '../shared/late.module.css': '.late { color: red }',
    };
    await withDevApp(files, async (app) => {
      await app.waitFor('/bundle.js', 'OLD');
      await app.edit(
        (n) => app.put('src/main.js', `import "../../shared/late.scss"; console.log(${n});`),
        'error',
      );
      await app.edit(
        (n) => app.put('../shared/late.scss', `$c: ${n}px; .late { width: $c }`),
        'full-reload',
      );
      expect(rule(await app.waitFor(BUNDLE, 'px'), 'late').body).toContain('width');
      await app.edit(
        (n) =>
          app.put(
            'src/main.js',
            `import s from "../../shared/late.module.css"; console.log(s.late, ${n});`,
          ),
        'full-reload',
      );
      await app.waitFor('/bundle.js', 'late_late__');
    });
  }, 40000);

  test('dev: a broken one no longer matters once its import is gone', async () => {
    const files = {
      'index.html': page(),
      'src/main.js': 'console.log("OLD");',
      '../shared/broken.scss': '.a { color: $missing }',
      '../shared/_tokens.scss': '$c: red',
      '../shared/look.scss': '@use "./tokens"; .look { color: tokens.$c }',
    };
    await withDevApp(files, async (app) => {
      await app.waitFor('/bundle.js', 'OLD');
      await app.edit(
        (n) => app.put('src/main.js', `import "../../shared/broken.scss"; console.log(${n});`),
        'error',
      );
      await app.edit((n) => app.put('src/main.js', `console.log("FREE${n}");`), 'full-reload');
      await app.edit((n) => app.put('src/main.js', `console.log("NEXT${n}");`), 'update');

      // The repair can be in a file that no successful run has named.
      app.put('../shared/_tokens.scss', '$c: ;');
      await app.edit(
        (n) => app.put('src/main.js', `import "../../shared/look.scss"; console.log(${n});`),
        'error',
      );
      await app.edit((n) => app.put('../shared/_tokens.scss', `$c: ${n}px;`), 'full-reload');
      await app.waitFor(BUNDLE, 'px');

      // A new neighbour is found, and a deleted stylesheet can come back.
      app.put('../shared/late.js', 'console.log("LATE");');
      await app.edit(
        (n) =>
          app.put(
            'src/main.js',
            `import "../../shared/look.scss"; import "../../shared/late.js"; console.log(${n});`,
          ),
        'full-reload',
      );
      await app.waitFor('/bundle.js', 'LATE');
      await app.edit(() => app.remove('../shared/look.scss'), 'error');
      await app.edit(
        (n) => app.put('../shared/look.scss', `$c: ${n}em; .look { width: $c }`),
        'full-reload',
      );
      await app.waitFor(BUNDLE, 'em');
    });
  }, 60000);

  test('errors of a styled app name its own files', async () => {
    const files = {
      'postcss.config.mjs': MARK,
      'index.html': page(),
      'src/main.js': 'import "./missing.js";',
      'src/own.css': '.own { color: red }',
    };
    const inApp = Object.entries(files).map(([path, contents]) => [`apps/web/${path}`, contents]);
    let message = '';
    try {
      buildWorkspace(Object.fromEntries(inApp));
    } catch (error) {
      message = String(error);
    }
    expect(message).toMatch(/zntc-app-outside-\w+\/apps\/web\/src\/main\.js:1:8/);
    expect(message).not.toContain('zntc-postcss-');
    await withDevApp(files, async (app) => {
      const error = await app.edit(
        (n) => app.put('src/main.js', `import "./missing${n}.js";`),
        'error',
      );
      expect(JSON.stringify(error)).toMatch(/app\/src\/main\.js/);
      expect(JSON.stringify(error)).not.toContain('zntc-postcss-');
    });
  }, 30000);

  test('are left to a plugin that loads them', async () => {
    const config = `export default { plugins: [{ name: 'own-sass', setup(build) {
      build.onLoad({ filter: /\\.scss$/ }, () => ({ contents: '.by-plugin { color: red }', loader: 'css' }));
    } }] };`;
    const main = 'import "../../shared/custom.scss";';
    const output = buildWorkspace({
      'apps/web/index.html': page(),
      'apps/web/zntc.config.mjs': config,
      'apps/web/src/main.js': main.replace('../../', '../../../'),
      'shared/custom.scss': 'not sass at all {{{',
    });
    expect(output).toContain('.by-plugin');
    const files = {
      'index.html': page(),
      'zntc.config.mjs': config,
      'src/main.js': main,
      '../shared/custom.scss': 'not sass at all {{{',
    };
    await withDevApp(files, async (app) => {
      await app.waitFor(BUNDLE, '.by-plugin');
    });
  }, 30000);

  test('dev: a stylesheet linked by the page', async () => {
    const files = {
      'index.html': page('<link rel="stylesheet" href="../shared/look.scss">'),
      'postcss.config.mjs': MARK,
      'src/main.js': '',
      '../shared/_tokens.scss': '$c: red;',
      '../shared/look.scss': '@use "./tokens"; .look { color: tokens.$c }',
    };
    await withDevApp(files, async (app) => {
      expect(count(rule(await app.waitFor('/look.css', '.look'), 'look').body, '--processed')).toBe(
        1,
      );
      await app.edit((n) => app.put('../shared/_tokens.scss', `$c: "NEW${n}";`), 'css-update');
      await app.waitFor('/look.css', 'NEW');
      await app.edit(
        (n) => app.put('../shared/look.scss', `.look { width: ${n}px }`),
        'css-update',
      );
      await app.waitFor('/look.css', 'px');
    });
  }, 30000);
});
