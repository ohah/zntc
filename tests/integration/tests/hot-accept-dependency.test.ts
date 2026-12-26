import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createContext, runInContext } from 'node:vm';
import {
  close,
  init,
  watch,
  type WatchOptions,
  type WatchRebuildEvent,
} from '../../../packages/core/index';
import { createFixture } from './helpers';

beforeAll(() => init(process.env.ZNTC_NAPI_PATH));
afterAll(() => close());

const script = 'http://host/files/out.js';

/** Runs the bundle in a page of its own and applies every edit to it as a dev server does. */
async function session(
  files: Record<string, string>,
  format: 'esm' | 'iife' | 'umd' | 'cjs' = 'esm',
  options: Partial<WatchOptions> = {},
) {
  const fixture = await createFixture({ 'package.json': '{"type":"module"}', ...files });
  const at = (name: string) => join(fixture.dir, name);
  const ready = Promise.withResolvers<unknown>();
  let next = Promise.withResolvers<WatchRebuildEvent>();
  const handle = watch({
    entryPoints: [at('main.js')],
    ...(options.splitting ? { outdir: at('out') } : { outfile: at('out/out.js') }),
    format,
    globalName: format === 'umd' ? 'Lib' : undefined,
    platform: 'browser',
    assetNames: '[name]',
    devMode: true,
    collectModuleCodes: true,
    onReady: ready.resolve,
    onRebuild: (event) => next.resolve(event),
    ...options,
  });
  await ready.promise;
  const log: string[] = [];
  const document = { baseURI: 'http://host/page/', currentScript: null as null | { src: string } };
  if (options.splitting || options.platform) document.currentScript = { src: script };
  const page = createContext({
    log: (...text: unknown[]) => log.push(text.join(' ')),
    location: { reload: () => log.push('reload') },
    document,
    module: { exports: {} },
    exports: {},
    setTimeout: (run: () => void) => run(),
    console,
    URL,
  });
  // As in a module script, an update cannot see the variables of the bundle.
  const code = readFileSync(at(options.splitting ? 'out/main.js' : 'out/out.js'), 'utf8')
    .split('import.meta.url')
    .join(`"${script}"`);
  runInContext(`(function () {${code}\n})()`, page);
  document.currentScript = null;
  return {
    log,
    async edit(name: string, text: string) {
      log.length = 0;
      next = Promise.withResolvers();
      writeFileSync(at(name), text);
      const event = await next.promise;
      expect(event.success).toBe(true);
      expect(event.graphChanged).toBeFalsy();
      page.updates = event.updates;
      runInContext('__zntc_apply_update(updates)', page);
      return [...log];
    },
    async stop() {
      handle.stop();
      await fixture.cleanup();
    },
  };
}

describe('import.meta.hot.accept with dependencies', () => {
  test('one dependency hands its new exports to the callback', async () => {
    const page = await session({
      'dep.js': 'log("dep runs"); export const value = 1;',
      'main.js': `import { value } from './dep.js'; log('main', value);
        import.meta.hot?.accept('./dep.js', (dep) => log('accepted', dep.value));`,
    });
    try {
      expect(page.log).toEqual(['dep runs', 'main 1']);
      // The importer does not run again, also not on the second edit.
      for (const value of [2, 3]) {
        const edited = `log("dep runs"); export const value = ${value};`;
        expect(await page.edit('dep.js', edited)).toEqual(['dep runs', `accepted ${value}`]);
      }
      const main = "import { value } from './dep.js'; log('main', value);";
      // That the importer accepts something else does not make it accept itself.
      expect(await page.edit('main.js', main)).toEqual(['reload']);
    } finally {
      await page.stop();
    }
  }, 30000);

  test('several dependencies come as a list with only the new one', async () => {
    const page = await session({
      'a.js': 'export const a = 1;',
      'lib/b.js': 'export const b = 1;',
      'main.js': `import { a } from './a.js'; import { b } from './lib/b.js'; log(a, b);
        if (import.meta.hot) import.meta.hot.accept(['./a.js', './lib/b.js'], ([one, two]) => {
          log('accepted', one && one.a, two && two.b);
        });`,
    });
    try {
      expect(await page.edit('lib/b.js', 'export const b = 2;')).toEqual(['accepted  2']);
      expect(await page.edit('a.js', 'export const a = 3;')).toEqual(['accepted 3 ']);
    } finally {
      await page.stop();
    }
  }, 30000);

  test('the page loads again if another importer would keep the old version', async () => {
    const page = await session({
      'dep.js': 'export const value = 1;',
      'other.js': "import { value } from './dep.js'; log('other', value);",
      'main.js': `import './other.js'; import { value } from './dep.js'; log('main', value);
        import.meta.hot.accept('./dep.js', () => log('accepted'));`,
    });
    try {
      expect(await page.edit('dep.js', 'export const value = 2;')).toEqual(['reload']);
    } finally {
      await page.stop();
    }
  }, 30000);

  test('a module with imports accepts itself and keeps its data', async () => {
    const source = (step: number) => `import { value } from './dep.js';
      const count = (import.meta.hot.data?.count ?? 0) + ${step};
      log('count', count, value);
      if (import.meta.hot) {
        import.meta.hot.accept((self) => log('self', self.step));
        import.meta.hot.dispose((data) => { data.count = count; });
      }
      export const step = ${step};`;
    const page = await session({
      'dep.js': 'export const value = 1;',
      'part.js': source(1),
      'main.js': "import { step } from './part.js'; log('main', step);",
    });
    try {
      expect(page.log).toEqual(['count 1 1', 'main 1']);
      // The callback of the version that ran before takes the new one.
      expect(await page.edit('part.js', source(10))).toEqual(['count 11 1', 'self 10']);
    } finally {
      await page.stop();
    }
  }, 30000);

  test.each(['esm', 'iife'] as const)('an entry that is the only module (%s)', async (format) => {
    const main = (text: string) => `log('${text}'); import.meta.hot.accept();`;
    const page = await session({ 'main.js': main('first') }, format);
    try {
      expect(page.log).toEqual(['first']);
      for (const text of ['second', 'third']) {
        expect(await page.edit('main.js', main(text))).toEqual([text]);
      }
    } finally {
      await page.stop();
    }
  });

  test('a change goes up to the modules that accept it', async () => {
    const main = `import './panel.js'; import { title } from './title.js'; log(title);
        import.meta.hot.accept('./title.js', (next) => log('accepted', next.title));
        globalThis.later = () => import('./unused.js');`;
    const page = await session({
      'words.js': "export const word = 'one'; import.meta.hot.dispose(() => log('dispose', word));",
      'text.js': `import { word } from './words.js'; export const text = \`<\${word}>\`; log('text', text);
        import.meta.hot.dispose(() => log('dispose text', word));`,
      'panel.js': `import { text } from './text.js'; log('panel', text); export const panel = text;
        import.meta.hot.accept();`,
      'title.js': "import { text } from './text.js'; export const title = 'title ' + text;",
      'unused.js': "import { word } from './words.js'; log('unused', word);",
      'main.js': main,
    });
    try {
      expect(page.log).toEqual(['text <one>', 'panel <one>', 'title <one>']);
      for (const [before, after] of [
        ['one', 'two'],
        ['two', 'three'],
      ]) {
        const source = `export const word = '${after}'; import.meta.hot.dispose(() => log('dispose', word));`;
        // Each module runs once, and one that never ran does not start to.
        expect(await page.edit('words.js', source)).toEqual([
          `dispose ${before}`,
          `dispose text ${before}`,
          `text <${after}>`,
          `panel <${after}>`,
          `accepted title <${after}>`,
        ]);
      }
      expect(await page.edit('main.js', main + 'log(1);')).toEqual(['reload']);
    } finally {
      await page.stop();
    }
  }, 30000);
});

for (const [format, address] of [
  ['esm', 'http://host/files/out.js'],
  ['iife', 'http://host/page/'],
] as const) {
  test(`import.meta.url in a bundle and its updates (${format})`, async () => {
    const source = (version: number) => `import { value } from './dep.js';
      log(${version}, value, import.meta.url, new URL('./icon.svg', import.meta.url), typeof import.meta);
      import.meta.hot.accept();`;
    const files = {
      'dep.js': 'export const value = 1;',
      'icon.svg': '<svg/>',
      'part.js': source(1),
      'main.js': "import './part.js'; log('main', import.meta.url);",
    };
    const page = await session(files, format);
    try {
      const icon = new URL('icon.svg', address);
      expect(page.log).toEqual([`1 1 ${address} ${icon} object`, `main ${address}`]);
      expect(await page.edit('part.js', source(2))).toEqual([`2 1 ${address} ${icon} object`]);
    } finally {
      await page.stop();
    }
  }, 30000);

  // Only an ES module can tell its address, and the bundle did not ask for it.
  test(`an update brings the first import.meta.url of a bundle (${format})`, async () => {
    const files = {
      'main.js': "import './part.js';",
      'part.js': "log('first'); import.meta.hot.accept();",
    };
    const page = await session(files, format);
    try {
      expect(page.log).toEqual(['first']);
      const edited = 'log(import.meta.url); import.meta.hot.accept();';
      expect(await page.edit('part.js', edited)).toEqual([format === 'esm' ? 'reload' : address]);
    } finally {
      await page.stop();
    }
  }, 30000);
}

for (const [name, format, address, options] of [
  ['esm', 'esm', script],
  ['iife', 'iife', 'http://host/page/'],
  ['umd', 'umd', 'http://host/page/'],
  ['cjs', 'cjs', 'http://host/page/'],
  ['iife for any platform', 'iife', script, { platform: 'neutral' }],
  ['iife with chunks', 'iife', script, { splitting: true, lazyCompilation: true }],
] as [string, 'esm' | 'iife' | 'umd' | 'cjs', string, Partial<WatchOptions>?][]) {
  // An update is evaluated on its own. A variable of the bundle that holds the address is not there.
  test(`import.meta as an object in a bundle and its updates (${name})`, async () => {
    const source = (version: number) => `const { url } = import.meta;
      const read = (meta) => meta.url;
      log(${version}, url, read(import.meta), { ...import.meta }.url, import.meta.url);
      log(new URL('./icon.svg', import.meta.url), typeof import.meta, import.meta.env?.MODE);
      import.meta.hot.accept();`;
    const files = { 'icon.svg': '<svg/>', 'part.js': source(1), 'main.js': "import './part.js';" };
    const page = await session(files, format, options);
    try {
      const lines = (version: number) => [
        [version, address, address, address, address].join(' '),
        `${new URL('icon.svg', address)} object `,
      ];
      expect(page.log).toEqual(lines(1));
      expect(await page.edit('part.js', source(2))).toEqual(lines(2));
    } finally {
      await page.stop();
    }
  }, 30000);

  test(`another name of import.meta does not ask for the address (${name})`, async () => {
    const source = (version: number) => `log(${version}, import.meta.env?.MODE, import.meta?.other);
      import.meta.hot.accept();`;
    const files = { 'part.js': source(1), 'main.js': "import './part.js';" };
    const page = await session(files, format, options);
    try {
      expect(page.log).toEqual(['1  ']);
      expect(await page.edit('part.js', source(2))).toEqual(['2  ']);
    } finally {
      await page.stop();
    }
  }, 30000);
}
