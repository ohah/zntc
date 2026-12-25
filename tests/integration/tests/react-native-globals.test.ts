import { afterAll, afterEach, beforeAll, describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createContext, runInContext } from 'node:vm';
import {
  build,
  close,
  init,
  watch,
  type BuildOptions,
  type WatchRebuildEvent,
} from '../../../packages/core/index';
import { createFixture, ZNTC_BIN } from './helpers';
import { decodeMappings, lookupMapping } from './sourcemap-helpers';

// React Native runs a bundle as one classic script. A top-level variable of such a script is a
// property of the global object, and one that is called like a global of React Native would
// replace it. The files below do what React Native's own do when it starts.

const files = {
  // Metro runs polyfills as functions, before every module.
  'error-guard.js': `let handler = (error) => { throw error; };
    const ErrorUtils = {
      setGlobalHandler(next) { handler = next; },
      reportFatalError(error) { handler(error, true); },
    };
    global.ErrorUtils = ErrorUtils;`,
  'ErrorUtils.js': 'export default global.ErrorUtils;',
  'MessageQueue.js': `const ErrorUtils = require('./ErrorUtils').default;
    export default class MessageQueue { fail(error) { ErrorUtils.reportFatalError(error); } }`,
  'EventTarget.js': 'export default class EventTarget { kind() { return "own"; } }',
  'CustomEvent.js': `import Event from './Event';
    export default class CustomEvent extends Event {}`,
  'Event.js': 'const Event = class { get type() { return "event"; } }; export default Event;',
  // Defines a global the way React Native's PolyfillFunctions do.
  'InitializeCore.js': `const polyfill = (name, getValue) => {
      const known = Object.getOwnPropertyDescriptor(global, name);
      if (known && !known.configurable) throw new Error(name + ' is not configurable');
      Object.defineProperty(global, name, { configurable: true, enumerable: true, get: getValue });
    };
    require('./ErrorUtils').default.setGlobalHandler((error) => reported.push(error.message));
    polyfill('EventTarget', () => require('./EventTarget').default);
    polyfill('CustomEvent', () => require('./CustomEvent').default);`,
  'performance.js': 'export let performance = { now: () => 1 }; export const URL = "own URL";',
  'index.js': `import './InitializeCore';
    import MessageQueue from './MessageQueue';
    import EventTarget from './EventTarget';
    import { performance, URL } from './performance';
    import { version } from './version';
    var navigator = 'own navigator';
    function fetch() { return 'own fetch'; }
    const show = (...list) => list.join(' ');
    globalThis.show = () => show(version, new EventTarget().kind(), new CustomEvent().type,
      performance.now(), URL, navigator, fetch());
    new MessageQueue().fail(new Error('reported'));
    throw new Error('thrown by the entry');`,
  'version.js': "export const version = 'v1';",
};
const shown = (version: string) => `${version} own event 1 own URL own navigator own fetch`;

/** What the bundle may add: the names that updates and tools need. */
const added = /^(show|__.*|\$RefreshReg\$|\$RefreshSig\$|\$zg)$/;
/** What the files above define on purpose. */
const defined = ['CustomEvent', 'ErrorUtils', 'EventTarget'];

function start(code: string) {
  const reported: string[] = [];
  const app = createContext({ reported, console, setTimeout: (run: () => void) => run() });
  runInContext(
    `var global = this;
     for (const name of ['performance', 'URL', 'navigator', 'fetch', 'Event', 'MessageQueue', 'handler'])
       global[name] = { native: name };`,
    app,
  );
  const before = { ...app };
  runInContext(code, app);
  const changed = Object.keys(app).filter(
    (name) => !added.test(name) && !defined.includes(name) && app[name] !== before[name],
  );
  expect(changed).toEqual([]);
  expect(typeof app.ErrorUtils.reportFatalError).toBe('function');
  return { app, reported };
}

describe('globals of React Native', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  let stop: (() => void) | undefined;
  beforeAll(() => init(process.env.ZNTC_NAPI_PATH));
  afterAll(() => close());
  afterEach(async () => {
    stop?.();
    stop = undefined;
    await fixture.cleanup();
  });
  const input = (): BuildOptions => ({
    entryPoints: [join(fixture.dir, 'index.js')],
    polyfills: [join(fixture.dir, 'error-guard.js')],
    platform: 'react-native',
    target: 'es5',
  });

  test.each([
    ['release', {}],
    ['minified', { minify: true }],
    ['development', { devMode: true }],
    ['minified development', { devMode: true, minify: true }],
  ] as const)('survive a bundle (%s)', async (_, options) => {
    fixture = await createFixture(files);
    const { outputFiles } = await build({ ...input(), ...options, write: false });
    const { app, reported } = start(outputFiles[0]!.text);
    expect(app.show()).toBe(shown('v1'));
    expect(reported).toEqual(['reported', 'thrown by the entry']);
  });

  test.each([
    ['release', {}],
    ['minified', { minify: true }],
  ] as const)(
    'are untouched by more variables than Hermes takes in one function (%s)',
    async (_, options) => {
      const list = Array.from({ length: 400 }, (_, i) => i);
      const names = (file: number) => Array.from({ length: 300 }, (_, i) => `v${file}_${i}`);
      const many = list.map((file) => [
        `many/${file}.js`,
        `export let ${names(file).join(' = 1, ')} = 1; export const more = () => ++v${file}_7;
          export const all = () => [${names(file)}];`,
      ]);
      fixture = await createFixture({
        ...files,
        ...Object.fromEntries(many),
        // Only every other file has an exports object that somebody reads.
        'version.js': `${list
          .map((file) =>
            file % 2
              ? `import * as m${file} from './many/${file}';`
              : `import { more as more${file}, all as all${file} } from './many/${file}';`,
          )
          .join('\n')}
          const files = [${list.map((file) => (file % 2 ? `m${file}` : `{ more: more${file}, all: all${file} }`))}];
          let sum = 0;
          for (const file of files) { file.more(); for (const value of file.all()) sum += value; }
          export const version = sum;`,
      });
      const { outputFiles } = await build({ ...input(), ...options, write: false });
      const code = outputFiles[0]!.text;
      // What does not fit into the innermost function is declared in the functions around it.
      const line = code.split('\n').find((text) => text.startsWith('(function() {var '))!;
      const sizes = line.split('(function() {').map((declared) => declared.split(',').length);
      for (const size of sizes) expect(size).toBeLessThan(65_536);
      const outside = sizes.reduce((all, size) => all + size);
      const inside = Array.from(code.matchAll(/(?<=^|;)var ([\w$, ]+);/gm), ([, list]) => list)
        .join()
        .split(',').length;
      expect(inside).toBeLessThan(65_536);
      expect(outside + inside).toBeGreaterThan(400 * 300);
      expect(start(code).app.show()).toBe(shown(`${400 * 301}`));
    },
  );

  // Its strict function moves into a variable in front of the export, and both are needed.
  test('a default function of a file in a cycle stays in a release', async () => {
    fixture = await createFixture({
      'package.json': '{"sideEffects":false}',
      'index.js': "import { build } from './style'; globalThis.out = build(2);",
      'style.js': `export { default as createBuilder } from './create';
        export { build } from './props';`,
      'props.js': `'use strict'; import createBuilder from './create';
        const builder = createBuilder({ x: 1 }); export const build = (x) => builder.x + x;`,
      'create.js': `'use strict'; import { limit } from './limit';
        export default function createBuilder({ x }) { return { x: Math.min(x, limit) }; }`,
      'limit.js': `'use strict'; import * as style from './style';
        export const all = () => style; export const limit = 5;`,
    });
    for (const minify of [false, true]) {
      const options = {
        entryPoints: [join(fixture.dir, 'index.js')],
        minify,
        write: false,
      } as const;
      const { outputFiles } = await build({ ...options, platform: 'react-native' });
      const app = createContext({});
      runInContext(outputFiles[0]!.text, app);
      expect(app.out).toBe(3);
    }
  });

  test('survive a bundle of the command line', async () => {
    const entry = files['index.js'].replace(/throw new Error.*/, '');
    fixture = await createFixture({ ...files, 'index.js': entry });
    const out = join(fixture.dir, 'out.js');
    const args = ['--bundle', join(fixture.dir, 'index.js'), '--platform=react-native'];
    args.push('--rn-platform=ios', `--polyfill=${join(fixture.dir, 'error-guard.js')}`, '-o', out);
    const { status, stderr } = spawnSync(ZNTC_BIN, args, { encoding: 'utf8' });
    expect([status, stderr]).toEqual([0, '']);
    const { app, reported } = start(readFileSync(out, 'utf8'));
    expect(app.show()).toBe(shown('v1'));
    expect(reported).toEqual(['reported']);
  });

  // Hermes compiles a function when it is called for the first time, and that takes longer the more
  // variables there are around it.
  test('and other modules are out of sight in development', async () => {
    fixture = await createFixture({
      'index.js': `import { value } from './other';
        const own = 'own';
        globalThis.show = (name) => eval('typeof ' + name) + value + own;`,
      'other.js': "\n\nconst hidden = 'MARKER'; export const value = ` ${hidden} `;",
    });
    const { outputFiles } = await build({
      entryPoints: [join(fixture.dir, 'index.js')],
      platform: 'react-native',
      target: 'es5',
      devMode: true,
      sourcemap: true,
      write: false,
    });
    const text = (end: string) => outputFiles.find(({ path }) => path.endsWith(end))!.text;
    const app = createContext({ setTimeout });
    runInContext(text('.js'), app);
    expect(['own', 'hidden'].map((name) => app.show(name))).toEqual([
      'string MARKER own',
      'undefined MARKER own',
    ]);
    const lines = text('.js').split('\n');
    const line = lines.findIndex((code) => code.includes('"MARKER"'));
    const { mappings, sources } = JSON.parse(text('.map'));
    expect(sources.some((source: string) => source.endsWith('other.js'))).toBe(true);
    const place = lookupMapping(decodeMappings(mappings), line, lines[line]!.indexOf('"MARKER"'));
    expect(place).toMatchObject({ srcLine: 2, srcCol: 15 });
  });

  test('survive an update, which finds everything it needs', async () => {
    fixture = await createFixture(files);
    const out = join(fixture.dir, 'out.js');
    const ready = Promise.withResolvers<unknown>();
    const events: WatchRebuildEvent[] = [];
    const watcher = watch({
      ...input(),
      devMode: true,
      collectModuleCodes: true,
      outfile: out,
      onReady: ready.resolve,
      onRebuild: (event) => events.push(event),
    });
    stop = () => watcher.stop();
    await ready.promise;
    const { app, reported } = start(readFileSync(out, 'utf8'));
    writeFileSync(join(fixture.dir, 'version.js'), "export const version = 'v2';");
    const entry = files['index.js'].replace(/throw new Error.*/, "globalThis.__again = 'yes';");
    writeFileSync(join(fixture.dir, 'index.js'), entry);
    const updates = () => events.flatMap((event) => event.updates ?? []);
    for (let i = 0; i < 250; i++) {
      if (updates().some(({ code }) => code.includes('__again'))) break;
      await Bun.sleep(20);
    }
    runInContext('for (var id in __zntc_modules) __zntc_make_hot(id).accept()', app);
    app.updates = updates();
    runInContext('__zntc_apply_update(updates)', app);
    expect(app.show()).toBe(shown('v2'));
    expect(app.__again).toBe('yes');
    expect(reported.at(-1)).toBe('reported');
  });
});
