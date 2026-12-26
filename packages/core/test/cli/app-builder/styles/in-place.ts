import { readdirSync, realpathSync } from 'node:fs';

import { withDevApp } from '../dev-hmr/dev-app';
import {
  CLI,
  RUNTIME,
  describe,
  expect,
  join,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  runCli,
  spawn,
  test,
  tmpdir,
  waitForText,
  writeFileSync,
} from '../helpers';
import { buildWorkspace } from '../workspace';

// Styles are prepared before the bundle. The sources stay where they are, and only the results are
// written, to a temporary folder.

const PAGE = '<!doctype html><head></head><script type="module" src="/src/main.js"></script>';
const SRC = `import { fileURLToPath } from 'node:url';
const src = fileURLToPath(new URL('./src', import.meta.url));`;
const KINDS: Record<string, Record<string, string>> = {
  PostCSS: { 'postcss.config.mjs': 'export default { plugins: [{ postcssPlugin: "none" }] };' },
  Sass: { 'src/x.scss': '$c: red; .x { color: $c }' },
  'CSS Modules': { 'src/x.module.css': '.x { color: red }' },
};
const FILES = {
  'index.html': PAGE,
  'zntc.config.mjs': `${SRC}\nexport default { alias: { '@': src } };`,
  'src/a.js': 'export const a = "MARK_A";',
  'src/b.css': '.once { color: blue }',
  'src/c.css': '@import "@/b.css"; .c { color: red }',
  'src/main.js': `import { a } from "@/a"; import { a as same } from "./a";
import { a as back } from "../../../shared/back.js"; import "@/c.css"; import "./b.css";
console.log(a, same, back);`,
};
// Adds one declaration to each rule, so skipped and repeated processing both show.
const MARK = {
  'apps/web/postcss.config.mjs': `export default { plugins: [{ postcssPlugin: 'mark', Rule(rule) {
  if (rule.marked) return;
  rule.marked = true;
  rule.append({ prop: '--processed', value: '1' });
} }] };`,
};
const BACK = 'export { a } from "../apps/web/src/a.js";';
const count = (text: string, mark: string) => text.split(mark).length - 1;

describe('CLI: Vite-style app builder > sources of a styled app', () => {
  for (const [kind, extra] of Object.entries(KINDS)) {
    test(`${kind}: an absolute alias and a file outside name the same modules`, () => {
      const files: Record<string, string> = { 'shared/back.js': BACK };
      for (const [path, source] of Object.entries({ ...FILES, ...extra })) {
        files[`apps/web/${path}`] = source;
      }
      const output = buildWorkspace(files);
      expect(count(output, 'MARK_A')).toBe(1);
      expect(count(output, '.once')).toBe(1);
    });
  }

  test('an alias reaches CSS Modules and Sass', () => {
    const output = buildWorkspace({
      'apps/web/index.html': PAGE,
      'apps/web/zntc.config.mjs': FILES['zntc.config.mjs'],
      'apps/web/src/card.module.css': '.card { color: red }',
      'apps/web/src/look.scss': '$c: red; .look { color: $c }',
      'apps/web/src/main.js':
        'import styles from "@/card.module.css"; import "@/look.scss"; console.log(styles.card);',
    });
    expect(output).toMatch(/\.card_card__[\w-]+/);
    expect(output).toMatch(/\.look\s*\{\s*color: red/);
  });

  test('dev: aliases and plugins that return a path keep one module, which is updated', async () => {
    const config = `${SRC}
export default {
  alias: { '@': src },
  plugins: [{
    name: 'names-the-original',
    setup(build) { build.onResolve({ filter: /^my-a$/ }, () => ({ path: src + '/a.js' })); },
  }],
};`;
    await withDevApp(
      {
        ...FILES,
        ...KINDS['PostCSS'],
        'zntc.config.mjs': config,
        'src/main.js': `import { a } from "@/a"; import { a as same } from "./a";
import { a as resolved } from "my-a"; console.log(a, same, resolved);`,
      },
      async (app) => {
        expect(count(await app.waitFor('/bundle.js', 'MARK_A'), 'MARK_A')).toBe(1);
        await app.edit((n) => app.put('src/a.js', `export const a = "NEXT_A${n}";`), 'update');
        const bundle = await app.waitFor('/bundle.js', 'NEXT_A');
        expect(count(bundle, 'NEXT_A')).toBe(1);
        expect(bundle).not.toContain('MARK_A');
      },
    );
  }, 20000);

  /** A folder for the temporary files of one command, and what it left there. */
  async function withTemporaryFolder<T>(run: (dir: string) => T | Promise<T>): Promise<T> {
    const dir = realpathSync(mkdtempSync(join(tmpdir(), 'zntc-in-place-')));
    try {
      return await run(dir);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  }
  const list = (dir: string) =>
    `readdirSync(${JSON.stringify(dir)}, { recursive: true, withFileTypes: true })`;
  const STYLES = {
    'apps/web/index.html': PAGE,
    'apps/web/src/card.module.css': '.card { color: red }',
    'apps/web/src/look.scss': '@use "./tokens"; .look { color: tokens.$c }',
    'apps/web/src/_tokens.scss': '$c: red;',
    'apps/web/src/plain.css': '.plain { color: red }',
    'apps/web/src/main.js':
      'import card from "./card.module.css"; import "./look.scss"; import "./plain.css"; import "./data"; console.log(card);',
  };

  test('only results are written, and they are gone afterwards', async () => {
    await withTemporaryFolder((dir) => {
      const data = Object.fromEntries(
        Array.from({ length: 200 }, (_, i) => [
          `apps/web/src/data/file${i}.js`,
          `export default ${i};`,
        ]),
      );
      const output = buildWorkspace(
        {
          ...STYLES,
          ...MARK,
          ...data,
          'apps/web/src/data/index.js': Object.keys(data)
            .map((_, i) => `import "./file${i}.js";`)
            .join(''),
          'apps/web/zntc.config.mjs': `import { readdirSync } from 'node:fs';
export default { plugins: [{ name: 'spy', setup(build) {
  build.onLoad({ filter: /main\\.js$/ }, () => {
    const names = ${list(dir)}.filter((e) => !e.isDirectory()).map((e) => e.name + (e.isFile() ? '' : ' link'));
    return { contents: 'import "./look.scss"; console.log("WRITTEN", ' + JSON.stringify(names.sort().join(' ')) + ');', loader: 'js' };
  });
} }] };`,
        },
        { env: { ...process.env, TMPDIR: dir, TEMP: dir, TMP: dir } },
      );
      const written = output.match(/"WRITTEN", "([^"]*)"/)![1]!.split(' ');
      expect(written).toEqual([
        '_tokens.css',
        '_tokens.css.js',
        'card.module.css',
        'card.module.css.js',
        'card.module.zntc.css',
        'look.css',
        'look.css.js',
        'plain.css',
      ]);
      expect(readdirSync(dir)).toEqual([]);
    });
  });

  test('two builds at once do not meet, and give the same result', async () => {
    const workspace = realpathSync(mkdtempSync(join(tmpdir(), 'zntc-two-builds-')));
    try {
      for (const [path, contents] of Object.entries({ ...STYLES, 'apps/web/src/data.js': '' })) {
        mkdirSync(join(workspace, path, '..'), { recursive: true });
        writeFileSync(join(workspace, path), contents);
      }
      const build = (name: string) =>
        new Promise<string>((done) => {
          const outdir = join(workspace, name);
          const args = [CLI, 'build', join(workspace, 'apps/web'), '--outdir', outdir];
          const child = spawn(RUNTIME, args, { cwd: workspace });
          child.once('exit', (code) =>
            done(
              [
                code,
                ...readdirSync(outdir).map((file) => readFileSync(join(outdir, file), 'utf8')),
              ].join('\n'),
            ),
          );
        });
      const [first, second] = await Promise.all([build('one'), build('two')]);
      expect(first).toMatch(/^0\n[^]*card_card__/);
      expect(second).toBe(first!);
    } finally {
      rmSync(workspace, { recursive: true, force: true });
    }
  }, 20000);

  test('building again gives the same files, from the disk cache as well', () => {
    const app = realpathSync(mkdtempSync(join(tmpdir(), 'zntc-build-again-')));
    try {
      const files = {
        'index.html': PAGE.replace('main.js', 'main.jsx'),
        'zntc.config.json': '{ "runBeforeMain": ["./src/before.js"] }',
        'node_modules/react/package.json': '{ "name": "react" }',
        // Development JSX tells the path of the source.
        'node_modules/react/jsx-dev-runtime.js':
          'export const jsxDEV = (...all) => all; export const Fragment = 0;',
        'src/card.module.css': '.card { color: red }',
        'src/before.js': 'console.log("BEFORE");',
        'src/first.js': 'import "./before.js";',
        'src/main.jsx':
          'import card from "./card.module.css"; import "./first.js"; console.log(<b className={card.card} />);',
      };
      for (const [path, contents] of Object.entries(files)) {
        mkdirSync(join(app, path, '..'), { recursive: true });
        writeFileSync(join(app, path), contents);
      }
      const build = (out: string) => {
        const args = ['build', '.', '--jsx-dev', '--cache-dir=kept', '--outdir', out];
        const { exitCode, stderr } = runCli(args, { cwd: app });
        expect(exitCode, stderr).toBe(0);
        const names = readdirSync(join(app, out)).sort();
        const texts = names.map((name) => readFileSync(join(app, out, name), 'utf8'));
        return { names, texts, cached: readdirSync(join(app, 'kept'), { recursive: true }).sort() };
      };
      const first = build('one');
      expect(build('two')).toEqual(first);
      const script = first.texts[first.names.findIndex((name) => name.endsWith('.js'))]!;
      expect(script).toContain(JSON.stringify(join(app, 'src/main.jsx')));
      expect(count(script, '"BEFORE"')).toBe(1);
    } finally {
      rmSync(app, { recursive: true, force: true });
    }
  }, 20000);

  test('a build that is aborted leaves nothing behind', async () => {
    await withTemporaryFolder(async (dir) => {
      const app = join(dir, 'app');
      const temporary = join(dir, 'tmp');
      mkdirSync(join(app, 'src'), { recursive: true });
      mkdirSync(temporary);
      writeFileSync(join(app, 'index.html'), PAGE);
      writeFileSync(join(app, 'src/main.js'), 'import "./a.css";');
      writeFileSync(join(app, 'src/a.css'), '.a { color: red }');
      writeFileSync(
        join(app, 'postcss.config.mjs'),
        `export default { plugins: [{ postcssPlugin: 'slow', Once() { console.error('WAITING'); return new Promise((r) => setTimeout(r, 60000)); } }] };`,
      );
      const env = { ...process.env, TMPDIR: temporary, TEMP: temporary, TMP: temporary };
      const child = spawn(RUNTIME, [CLI, 'build', app], { cwd: app, env });
      let text = '';
      child.stderr!.on('data', (data) => (text += data));
      await waitForText(() => text, 'WAITING', 10000);
      expect(readdirSync(temporary)).toHaveLength(1);
      const exited = new Promise((done) => child.once('exit', done));
      child.kill('SIGTERM');
      await exited;
      expect(readdirSync(temporary)).toEqual([]);
    });
  }, 20000);

  test('a.css and a.scss side by side are two stylesheets', async () => {
    const files = {
      'src/a.css': '.plain { color: red }',
      'src/a.scss': '$c: red; .sass { color: $c }',
      'src/b.module.css': '.one { color: red }',
      'src/b.module.scss': '$c: red; .two { color: $c }',
      'src/only.scss': '$c: red; .only { color: $c }',
      'src/main.js': `import "./a.css"; import "./a.scss"; import "./only.css";
import one from "./b.module.css"; import two from "./b.module.scss"; console.log(one.one, two.two);`,
    };
    const output = buildWorkspace(
      Object.fromEntries(
        Object.entries({ ...files, 'index.html': PAGE }).map(([path, text]) => [
          `apps/web/${path}`,
          text,
        ]),
      ),
    );
    for (const name of [
      '\\.plain',
      '\\.sass',
      '\\.only',
      '\\.\\w*one__[\\w-]+',
      '\\.\\w*two__[\\w-]+',
    ]) {
      expect(output.match(new RegExp(`${name} \\{`, 'g')), name).toHaveLength(1);
    }
    await withDevApp({ ...files, 'index.html': PAGE, 'src/a.css': '.gone {}' }, async (app) => {
      const css = await app.waitFor('/__zntc_bundle.css', '.sass');
      expect(css).toContain('.gone');
      // Its name is free again.
      app.remove('src/a.css');
      app.put('src/main.js', 'import "./a.scss"; console.log("NEXT");');
      await app.waitFor('/bundle.js', 'NEXT');
      await app.edit((n) => app.put('src/a.scss', `.sass { width: ${n}px }`), 'css-update');
      expect(await app.waitFor('/__zntc_bundle.css', 'px')).not.toContain('.gone');
    });
  }, 30000);

  test('files that were made for the bundler are no modules of the app', () => {
    const output = buildWorkspace({
      ...STYLES,
      'apps/web/src/data.js': '',
      'apps/web/src/main.js':
        'import "./look.scss"; console.log(Object.keys(import.meta.glob("./*.{js,css}")), "KEYS");',
    });
    const keys = output.match(/(?:Object\.keys\()([^]*?)"KEYS"/)![1]!;
    expect(keys.match(/"\.\/[^"]+"(?=:)/g)!.sort()).toEqual([
      '"./card.module.css"',
      '"./data.js"',
      '"./plain.css"',
    ]);
  });

  test('names in the output are those of the sources, also for styles from outside', () => {
    const files = {
      ...STYLES,
      'apps/web/src/main.js': `${STYLES['apps/web/src/main.js'].replace('./data', '../../../shared/look.scss')}
import shared from "../../../shared/tag.module.css"; console.log(shared.tag);`,
      'shared/look.scss': '$c: red; .shared { color: $c }',
      'shared/tag.module.css': '.tag { color: red }',
    };
    const run = () => buildWorkspace(files, { args: ['--sourcemap', '--metafile=out/meta.json'] });
    const strip = (text: string) => text.replace(/zntc-app-outside-\w+/g, 'WORKSPACE');
    const output = strip(run());
    expect(output).toBe(strip(run()));
    expect(output).not.toContain('zntc-styles-');
    expect(output).toContain('src/card.module.css.js');
    expect(output).toContain('shared/tag.module.css.js');
  });

  test('a load hook gets the file with the contents, and the real path of any other', () => {
    const output = buildWorkspace({
      ...STYLES,
      ...MARK,
      'apps/web/src/data.js': 'export {};',
      'apps/web/zntc.config.mjs': `import { readFileSync } from 'node:fs';
export default { plugins: [{ name: 'reads', setup(build) {
  build.onLoad({ filter: /\\.css$/ }, ({ path }) => ({ contents: readFileSync(path, 'utf8') + '/* READ */', loader: 'css' }));
  build.onLoad({ filter: /data\\.js$/ }, ({ path }) => ({ contents: 'console.log(' + JSON.stringify(path) + ')', loader: 'js' }));
} }] };`,
    });
    for (const name of ['card__[\\w-]+', 'look', 'plain']) {
      expect(output).toMatch(new RegExp(`${name} \\{[^}]*--processed: 1;?\\s*\\}\\s*/\\* READ`));
    }
    expect(output).toMatch(/"[^"]*zntc-app-outside-\w+\/apps\/web\/src\/data\.js"/);
  });

  test('a plugin that cannot find compiled Sass is told where it comes from', () => {
    const files = {
      'apps/web/index.html': PAGE,
      'apps/web/src/main.js': 'import "./a.css";',
      'apps/web/src/a.css': '@inline "./theme.css";',
      'apps/web/src/theme.scss': '.theme { color: red }',
      'apps/web/postcss.config.cjs': `const { readFileSync } = require('node:fs'); const { dirname, join } = require('node:path');
module.exports = { plugins: [{ postcssPlugin: 'inline', Once(root) { root.walkAtRules('inline', (rule) => {
  rule.replaceWith(readFileSync(join(dirname(root.source.input.file), rule.params.slice(1, -1)), 'utf8')); }); } }] };`,
    };
    expect(() => buildWorkspace(files)).toThrow(
      /src\/theme\.css does not exist, there is only .*src\/theme\.scss/,
    );
  });

  test('dev: a folder of styles that is renamed, and a PostCSS config that comes and goes', async () => {
    const files = {
      'index.html': PAGE,
      'src/main.js': 'import "./old/a.scss"; import "./old/b.css"; console.log("OLD");',
      'src/old/a.scss': '@use "./part"; .a { color: part.$c }',
      'src/old/_part.scss': '$c: red;',
      'src/old/b.css': '.b { color: red }',
    };
    const BUNDLE = '/__zntc_bundle.css';
    await withDevApp(files, async (app) => {
      await app.waitFor(BUNDLE, '.a');
      app.rename('src/old', 'src/new');
      app.put('src/main.js', files['src/main.js'].replaceAll('old', 'new').replace('OLD', 'NEW'));
      await app.waitFor('/bundle.js', 'NEW');
      await app.waitFor(BUNDLE, '.a');
      await app.edit((n) => app.put('src/new/_part.scss', `$c: rgb(${n}, 0, 9);`), 'full-reload');
      await app.waitFor(BUNDLE, '0, 9)');

      const config = MARK['apps/web/postcss.config.mjs'];
      await app.edit((n) => app.put('postcss.config.mjs', `${config}//${n}`), 'full-reload');
      const processed = await app.waitFor(BUNDLE, '--processed');
      expect(processed.match(/--processed/g)).toHaveLength(2);
      await app.edit(() => app.remove('postcss.config.mjs'), 'full-reload');
      const deadline = Date.now() + 5000;
      while ((await app.get(BUNDLE)).includes('--processed') && Date.now() < deadline) {
        await new Promise((r) => setTimeout(r, 50));
      }
      const plain = await app.get(BUNDLE);
      expect(plain).not.toContain('--processed');
      expect(plain).toContain('.b');
    });
  }, 40000);
});
