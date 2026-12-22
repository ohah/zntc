import { dirname } from 'node:path';

import {
  CLI,
  RUNTIME,
  describe,
  expect,
  findFreePort,
  join,
  mkdirSync,
  mkdtempSync,
  rmSync,
  spawn,
  test,
  tmpdir,
  waitForServer,
  writeFileSync,
} from '../helpers';
import { type HmrMessage, waitForHmrBroadcast } from './hmr-wait';

// `@inline "./file"` copies the `MARK_*` words of another file and reports it as
// a dependency, like an import or a class scanner. Every run also appends
// `.processed`, so running twice over its own output is visible.
const POSTCSS_CONFIG = `
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
export default {
  plugins: [{
    postcssPlugin: 'inline-marks',
    Once(root, { result }) {
      const from = root.source.input.file;
      root.walkAtRules('inline', (rule) => {
        const file = join(dirname(from), rule.params.replaceAll('"', ''));
        const marks = readFileSync(file, 'utf8').match(/MARK_\\w+/g) ?? [];
        result.messages.push({ type: 'dependency', plugin: 'inline-marks', file, parent: from });
        rule.replaceWith('.inlined{content:"' + marks.join(' ') + '"}');
      });
      root.append('.processed{color:red}');
    },
  }],
};`;
const LINK = '<link rel="stylesheet" href="/src/main.css">';
const SCRIPT = '<script type="module" src="/src/entry.js"></script>';

interface DevApp {
  put(path: string, contents: string): void;
  get(path: string): Promise<string>;
  waitFor(path: string, text: string): Promise<string>;
  /** Edit until a matching message arrives. `attempt` keeps retries distinct. */
  edit(change: (attempt: number) => void, type: string): Promise<HmrMessage | undefined>;
}

async function withDevApp(
  files: Record<string, string>,
  run: (app: DevApp) => Promise<void>,
): Promise<void> {
  const dir = mkdtempSync(join(tmpdir(), 'zntc-app-dev-css-deps-'));
  const put = (path: string, contents: string) => {
    mkdirSync(dirname(join(dir, path)), { recursive: true });
    writeFileSync(join(dir, path), contents);
  };
  for (const [path, contents] of Object.entries(files)) put(path, contents);
  const port = await findFreePort();
  const proc = spawn(RUNTIME, [CLI, 'dev', dir, `--port=${port}`], { cwd: dir });
  const get = (path: string) => fetch(`http://localhost:${port}${path}`).then((r) => r.text());
  try {
    await waitForServer(port);
    await run({
      put,
      get,
      async waitFor(path, text) {
        const deadline = Date.now() + 5000;
        let body = await get(path);
        while (!body.includes(text) && Date.now() < deadline) {
          await new Promise((r) => setTimeout(r, 50));
          body = await get(path);
        }
        expect(body).toContain(text);
        return body;
      },
      async edit(change, type) {
        return (await waitForHmrBroadcast(port, change, (m) => m.type === type)).result;
      },
    });
  } finally {
    proc.kill();
    rmSync(dir, { recursive: true, force: true });
  }
}

const processedCount = (css: string) => css.split('.processed').length - 1;

describe('CLI: Vite-style app builder > dev HMR > PostCSS dependencies', () => {
  test('editing an inlined partial refreshes the stylesheet that includes it', async () => {
    await withDevApp(
      {
        'index.html': LINK + SCRIPT,
        'postcss.config.mjs': POSTCSS_CONFIG,
        'src/entry.js': 'console.log("ok");',
        'src/main.css': '@inline "./partial.css";',
        'src/partial.css': '.p{content:"MARK_OLD"}',
      },
      async (app) => {
        await app.waitFor('/src/main.css', 'MARK_OLD');
        const message = await app.edit(
          (n) => app.put('src/partial.css', `.p{content:"MARK_NEW${n}"}`),
          'css-update',
        );
        // The partial has no link of its own. Naming it would reload the page.
        expect(message?.href).toBe('/src/main.css');
        expect(processedCount(await app.waitFor('/src/main.css', 'MARK_NEW'))).toBe(1);
      },
    );
  }, 20000);

  test('editing a script refreshes stylesheets generated from its contents', async () => {
    await withDevApp(
      {
        'index.html': SCRIPT,
        'postcss.config.mjs': POSTCSS_CONFIG,
        'src/entry.js': 'import "./main.css"; import "./theme.scss"; console.log("MARK_OLD");',
        'src/main.css': '@inline "./entry.js";',
        'src/theme.scss': '$c: red; .t{color:$c} @inline "./entry.js";',
      },
      async (app) => {
        await app.waitFor('/src/main.css', 'MARK_OLD');
        await app.waitFor('/src/theme.css', 'MARK_OLD');
        await app.edit(
          (n) =>
            app.put(
              'src/entry.js',
              `import "./main.css"; import "./theme.scss"; console.log("MARK_NEW${n}");`,
            ),
          'css-update',
        );
        expect(processedCount(await app.waitFor('/src/main.css', 'MARK_NEW'))).toBe(1);
        expect(processedCount(await app.waitFor('/src/theme.css', 'MARK_NEW'))).toBe(1);
        // The private copy of the script still imports the generated stylesheet.
        await app.waitFor('/bundle.js', 'MARK_NEW');
      },
    );
  }, 20000);

  test('a CSS Module is rebuilt with its class map, without reprocessing twice', async () => {
    await withDevApp(
      {
        'index.html': LINK + SCRIPT,
        'postcss.config.mjs': POSTCSS_CONFIG,
        'src/entry.js': 'import s from "./card.module.css"; console.log(s.card);',
        'src/card.module.css': '.card{color:red} @inline "./partial.css";',
        'src/partial.css': '.p{content:"MARK_OLD"}',
        'src/main.css': '.unrelated{color:red}',
      },
      async (app) => {
        await app.waitFor('/src/card.module.zntc.css', 'MARK_OLD');
        await app.edit(
          (n) => app.put('src/partial.css', `.p{content:"MARK_NEW${n}"}`),
          'full-reload',
        );
        await app.waitFor('/src/card.module.zntc.css', 'MARK_NEW');
        expect(processedCount(await app.get('/src/main.css'))).toBe(1);
      },
    );
  }, 20000);

  test('a stylesheet that failed recovers when the missing partial appears', async () => {
    await withDevApp(
      {
        'index.html': LINK + SCRIPT,
        'postcss.config.mjs': POSTCSS_CONFIG,
        'src/entry.js': 'console.log("ok");',
        'src/main.css': '.start{color:red}',
      },
      async (app) => {
        await app.waitFor('/src/main.css', '.start');
        const error = await app.edit(
          (n) => app.put('src/main.css', `/* ${n} */ @inline "./late.css";`),
          'error',
        );
        expect(error).toBeDefined();
        await app.edit((n) => app.put('src/late.css', `.l{content:"MARK_LATE${n}"}`), 'css-update');
        await app.waitFor('/src/main.css', 'MARK_LATE');
      },
    );
  }, 20000);

  test('scripts that import Sass or CSS Modules keep updating without PostCSS', async () => {
    const source = (mark: string) =>
      `import "./a.scss"; import s from "./b.module.css"; console.log(s.b, "${mark}");`;
    await withDevApp(
      {
        'index.html': SCRIPT,
        'src/entry.js': source('MARK_OLD'),
        'src/a.scss': '.a{color:red}',
        'src/b.module.css': '.b{color:red}',
      },
      async (app) => {
        await app.waitFor('/bundle.js', 'MARK_OLD');
        await app.edit((n) => app.put('src/entry.js', source(`MARK_NEW${n}`)), 'update');
        await app.waitFor('/bundle.js', 'MARK_NEW');
      },
    );
  }, 20000);
});
