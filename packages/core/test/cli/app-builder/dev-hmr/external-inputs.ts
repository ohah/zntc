import { describe, expect, test } from '../helpers';
import { withDevApp } from './dev-app';

// Replaces `@inline "./file"` by a rule naming the file's marker, and reports the
// file the way PostCSS plugins do.
const INLINE = `
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
export default { plugins: [{ postcssPlugin: 'inline', Once(root, { result }) {
  root.walkAtRules('inline', (rule) => {
    const file = join(dirname(root.source.input.file), rule.params.slice(1, -1));
    result.messages.push({ type: 'dependency', plugin: 'inline', file });
    rule.replaceWith('.inlined{content:"' + readFileSync(file, 'utf8').trim() + '"}');
  });
} }] };`;
const page = (head = '') =>
  `<!doctype html><html><head>${head}</head><body><script type="module" src="/src/main.js"></script></body></html>`;
// A workspace package: installed by a link to its directory next to the app.
const PACKAGE = { 'node_modules/@acme/ui': '../../../ui' };

describe('CLI: Vite-style app builder > dev HMR > inputs outside the app', () => {
  test('a stylesheet follows a partial of a workspace package', async () => {
    const files = {
      'index.html': page('<link rel="stylesheet" href="/src/app.css">'),
      'postcss.config.mjs': INLINE,
      'src/main.js': '',
      'src/app.css': '@inline "../node_modules/@acme/ui/tokens.css";',
      '../ui/tokens.css': 'OLD',
    };
    await withDevApp(
      files,
      async (app) => {
        await app.waitFor('/src/app.css', 'OLD');
        const updated = await app.edit((n) => app.put('../ui/tokens.css', `NEW${n}`), 'css-update');
        expect(updated?.href).toBe('/src/app.css');
        await app.waitFor('/src/app.css', 'NEW');

        // The whole package can disappear and return, as when switching branches.
        await app.edit((n) => {
          app.put('../ui/tokens.css', `GONE${n}`);
          app.remove('../ui');
        }, 'error');
        await app.edit((n) => app.put('../ui/tokens.css', `BACK${n}`), 'css-update');
        await app.waitFor('/src/app.css', 'BACK');
      },
      { links: PACKAGE },
    );
  }, 30000);

  test('Sass follows a partial of a workspace package', async () => {
    const files = {
      'index.html': page(),
      'src/main.js': 'import "./app.scss";',
      'src/app.scss': '@use "../node_modules/@acme/ui/tokens"; .a{content:tokens.$mark}',
      '../ui/_tokens.scss': '$mark: "OLD";',
    };
    await withDevApp(
      files,
      async (app) => {
        await app.waitFor('/src/app.css', 'OLD');
        await app.edit((n) => app.put('../ui/_tokens.scss', `$mark: "NEW${n}";`), 'full-reload');
        await app.waitFor('/src/app.css', 'NEW');
      },
      { links: PACKAGE },
    );
  }, 20000);

  test('styled apps follow relative paths out of the app', async () => {
    const files = {
      'index.html': page('<link rel="stylesheet" href="/src/plain.css">'),
      'postcss.config.mjs': INLINE,
      'src/main.js': 'import "./app.scss"; import "../../shared/main.js";',
      'src/app.scss': '@use "../../shared/tokens"; .a{content:tokens.$mark}',
      'src/plain.css': '@inline "../../shared/mark.txt";',
      '../shared/_tokens.scss': '$mark: "OLD";',
      '../shared/main.js': 'import "dep"; console.log("OLD");',
      '../shared/mark.txt': 'OLD',
      '../node_modules/dep/package.json': '{"name":"dep","main":"index.js"}',
      '../node_modules/dep/index.js': 'console.log("DEP");',
    };
    await withDevApp(files, async (app) => {
      await app.waitFor('/src/plain.css', 'OLD');
      await app.waitFor('/src/app.css', 'OLD');
      await app.waitFor('/bundle.js', '"DEP"');
      await app.edit((n) => app.put('../shared/mark.txt', `NEW${n}`), 'css-update');
      await app.waitFor('/src/plain.css', 'NEW');
      await app.edit((n) => app.put('../shared/_tokens.scss', `$mark: "NEW${n}";`), 'full-reload');
      await app.waitFor('/src/app.css', 'NEW');
      await app.edit((n) => app.put('../shared/main.js', `console.log("NEW${n}");`), 'update');
      await app.waitFor('/bundle.js', '"NEW');

      // A directory next to the app that did not exist when the server started.
      app.put('../fresh/_tokens.scss', '$mark: "FRESH";');
      await app.edit(
        (n) => app.put('src/app.scss', `@use "../../fresh/tokens"; .a${n}{content:tokens.$mark}`),
        'css-update',
      );
      await app.waitFor('/src/app.css', 'FRESH');
    });
  }, 30000);

  test('files the page takes from outside the app are served again', async () => {
    const files = {
      'index.html': page(
        '<link rel="stylesheet" href="../shared/base.css"><script src="../shared/boot.js"></script>',
      ),
      'src/main.js': '',
      '../shared/base.css': '.old{background:url(./bg.svg)}',
      '../shared/bg.svg': '<svg id="OLD"/>',
      '../shared/boot.js': '"OLD"',
    };
    await withDevApp(files, async (app) => {
      await app.waitFor('/base.css', '.old');
      await app.edit(
        (n) => app.put('../shared/base.css', `.new${n}{background:url(./bg.svg)}`),
        'full-reload',
      );
      await app.waitFor('/base.css', '.new');
      await app.edit((n) => app.put('../shared/bg.svg', `<svg id="NEW${n}"/>`), 'full-reload');
      await app.waitFor('/bg.svg', 'NEW');
      await app.edit((n) => app.put('../shared/boot.js', `"NEW${n}"`), 'full-reload');
      await app.waitFor('/boot.js', 'NEW');
    });
  }, 20000);
});
