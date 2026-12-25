import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { spawn, type ChildProcess } from 'node:child_process';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';

import { findFreePort, waitForServer } from '@zntc/test-helpers';

import { close, init, watch } from '../../../packages/core/index';
import {
  createFixture,
  killAndWait,
  linkNodeModules,
  sampleMemoryKB,
  ZNTC_JS_CLI,
} from './helpers';

// A development server runs all day. What one save leaves behind adds up.
const SAVES = 30;
// Caches still fill up after the first saves. With a leak it was more than 600.
const LIMIT_MB = 150;

// Large enough that a copy of what is known about it shows up in the memory of the process.
const vendor = Array.from(
  { length: 6000 },
  (_, i) =>
    `function part${i}(a, b) { var c = a + b; return c > ${i} ? part${(i * 7) % 6000}(b, c) : exports.last = c; }`,
);

const packageFiles = {
  'node_modules/vendor/package.json': '{"name":"vendor","main":"index.js"}',
  'node_modules/vendor/index.js': `${vendor.join('\n')}\nexports.part0 = part0;`,
};

describe('memory of a watched build', () => {
  beforeAll(() => init(process.env.ZNTC_NAPI_PATH));
  afterAll(() => close());

  for (const devMode of [false, true]) {
    test(`does not grow with every save (devMode: ${devMode})`, async () => {
      const fixture = await createFixture({
        'main.js':
          'import vendor from "vendor"; import { n } from "./n.js"; console.log(vendor, n);',
        'n.js': 'export const n = 0;',
        ...packageFiles,
      });
      let rebuilt = Promise.withResolvers<void>();
      const handle = watch({
        entryPoints: [join(fixture.dir, 'main.js')],
        outdir: join(fixture.dir, 'out'),
        platform: 'browser',
        devMode,
        // Files the bundle does not contain are followed, too.
        watchFolders: [fixture.dir],
        onReady: () => rebuilt.resolve(),
        onRebuild: () => rebuilt.resolve(),
      });
      try {
        await rebuilt.promise;
        const save = async (path: string, text: string) => {
          rebuilt = Promise.withResolvers<void>();
          writeFileSync(join(fixture.dir, path), text);
          await rebuilt.promise;
        };
        let before = 0;
        for (let n = 1; n <= 5 + SAVES; n++) {
          if (n === 6) before = await sampleMemoryKB(process.pid);
          if (n % 2) await save('n.js', `export const n = ${n};`);
          else await save('notes.txt', `${n}`);
        }
        const grown = ((await sampleMemoryKB(process.pid)) - before) / 1024;
        console.log(`[dev-memory] watch: ${grown.toFixed(0)} MB in ${SAVES} saves`);
        expect(grown).toBeLessThan(LIMIT_MB);
      } finally {
        handle.stop();
        await fixture.cleanup();
      }
    }, 120000);
  }
});

describe('memory of the development server', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  let server: ChildProcess;
  let tabs: WebSocket[];

  /** Resolves when every open page was told about the save. */
  const save = async (path: string, text: string) => {
    const told = tabs.map(
      (tab) =>
        new Promise<void>((resolve) =>
          tab.addEventListener('message', () => resolve(), { once: true }),
        ),
    );
    writeFileSync(join(fixture.dir, path), text);
    await Promise.all(told);
  };

  beforeAll(async () => {
    fixture = await createFixture({
      'index.html':
        '<!doctype html><title>x</title><main class="text-red-500"></main><script type="module" src="/src/main.js"></script>',
      'src/main.js': [
        'import vendor from "vendor";',
        'import { label } from "./label.js";',
        'import names from "./a.module.css";',
        'import "./b.scss";',
        'import "./c.css";',
        'console.log(vendor, label, names);',
      ].join('\n'),
      'src/label.js': 'export const label = 0;',
      'src/a.module.css': '.a { color: red }',
      'src/b.scss': '$c: red; .b { color: $c }',
      'src/c.css': '@import "tailwindcss";\n@source "../index.html";\n',
      'postcss.config.mjs': 'export default { plugins: { "@tailwindcss/postcss": {} } };',
      ...packageFiles,
    });
    await linkNodeModules(fixture.dir, ['tailwindcss', '@tailwindcss/postcss']);
    const port = await findFreePort();
    server = spawn('node', [ZNTC_JS_CLI, 'dev', fixture.dir, '--port', String(port)], {
      cwd: fixture.dir,
      stdio: 'ignore',
    });
    await waitForServer(port);
    tabs = await Promise.all(
      [1, 2, 3].map(async () => {
        const tab = new WebSocket(`ws://localhost:${port}/__hmr`);
        await new Promise((resolve) => tab.addEventListener('message', resolve, { once: true }));
        return tab;
      }),
    );
  }, 60000);

  afterAll(async () => {
    for (const tab of tabs ?? []) tab.close();
    if (server) await killAndWait(server);
    await fixture?.cleanup();
  });

  for (const [kind, path, text] of [
    ['a script', 'src/label.js', (n: number) => `export const label = ${n};`],
    ['a CSS module', 'src/a.module.css', (n: number) => `.a { width: ${n}px }`],
    ['a Sass file', 'src/b.scss', (n: number) => `$c: ${n}px; .b { width: $c }`],
    [
      'a stylesheet for PostCSS and Tailwind',
      'src/c.css',
      (n: number) => `@import "tailwindcss";\n@source "../index.html";\n.c { width: ${n}px }`,
    ],
  ] as const) {
    test(`does not grow with every save of ${kind}`, async () => {
      // The first saves fill caches that stay.
      for (let n = 1; n <= 5; n++) await save(path, text(n));
      const before = await sampleMemoryKB(server.pid!);
      for (let n = 1; n <= SAVES; n++) await save(path, text(100 + n));
      const grown = ((await sampleMemoryKB(server.pid!)) - before) / 1024;
      console.log(`[dev-memory] ${kind}: ${grown.toFixed(0)} MB in ${SAVES} saves`);
      expect(grown).toBeLessThan(LIMIT_MB);
    }, 120000);
  }
});
