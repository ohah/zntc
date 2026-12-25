import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, test } from 'bun:test';
import { realpathSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import {
  build,
  buildSync,
  close,
  init,
  vitePlugin,
  watch,
  type BuildOptions,
  type WatchRebuildEvent,
  type ZntcPlugin,
} from '../../../packages/core/index';
import { createFixture } from './helpers';

let fixture: Awaited<ReturnType<typeof createFixture>>;
const at = (name: string) => join(fixture.dir, name);

beforeAll(() => init(process.env.ZNTC_NAPI_PATH));
afterAll(() => close());
beforeEach(async () => {
  fixture = await createFixture({
    'package.json': '{"type":"module"}',
    'main.js': '',
    'x.js': 'export const x = "file x";',
    'lib/y.js': 'export const y = "file y";',
    'lib/node_modules/dep/index.js': 'export const dep = "dep";',
  });
});
afterEach(() => fixture.cleanup());

async function run(source: string, plugins: ZntcPlugin[], options: Partial<BuildOptions> = {}) {
  writeFileSync(at('main.js'), source);
  const input = {
    entryPoints: [at('main.js')],
    format: 'esm',
    plugins,
    ...options,
  } as BuildOptions;
  const results = [await build(input), buildSync(input)];
  const printed = results.map((result) => {
    expect(result.errors).toEqual([]);
    writeFileSync(at('out.js'), result.outputFiles[0].text);
    const ran = Bun.spawnSync(['node', at('out.js')]);
    return ran.stdout.toString() + ran.stderr.toString();
  });
  expect(printed[1]).toBe(printed[0]);
  return { printed: printed[0].trim(), result: results[0] };
}

/** `name:path` is `path` of the namespace `name`. */
function owns(name: string, load: Parameters<Parameters<ZntcPlugin['setup']>[0]['onLoad']>[1]) {
  return {
    name,
    setup(b) {
      const prefix = `${name}:`;
      b.onResolve({ filter: new RegExp(`^${prefix}`) }, ({ path }) => ({
        path: path.slice(prefix.length),
        namespace: name,
      }));
      b.onLoad({ filter: /.*/, namespace: name }, load);
    },
  } satisfies ZntcPlugin;
}

describe('plugin namespaces', () => {
  test('the example of the README leaves files alone', async () => {
    const plugin: ZntcPlugin = {
      name: 'virtual',
      setup(b) {
        b.onResolve({ filter: /^virtual:/ }, (args) => ({ path: args.path, namespace: 'virtual' }));
        b.onLoad({ filter: /.*/, namespace: 'virtual' }, () => ({
          contents: 'export const x = 1',
        }));
      },
    };
    const source =
      'import { x } from "virtual:config"; import { x as f } from "./x.js"; console.log(x, f);';
    expect((await run(source, [plugin])).printed).toBe('1 file x');
  });

  test('the same path is another module in another namespace', async () => {
    const load = ({ path, namespace }: { path: string; namespace: string }) => ({
      contents: `export const x = "${namespace} ${path}"`,
    });
    const source = `
      import { x } from "./x.js"; import { x as a } from "a:./x.js"; import { x as b } from "b:./x.js";
      import { x as again } from "a:./x.js";
      console.log(x, "|", a, "|", b, "|", again);`;
    const { printed, result } = await run(source, [owns('a', load), owns('b', load)], {
      metafile: true,
    });
    expect(printed).toBe('file x | a ./x.js | b ./x.js | a ./x.js');
    const inputs = Object.keys(JSON.parse(result.metafile!).inputs);
    expect(inputs.filter((name) => /^[ab]:/.test(name)).sort()).toEqual(['a:./x.js', 'b:./x.js']);
  });

  test('callbacks see the namespace of the module, and only theirs if they name one', async () => {
    const seen: string[] = [];
    const note = (hook: string, args: { path: string; namespace: string }) => {
      seen.push(`${hook} ${args.namespace} ${args.path.replace(realpathSync(fixture.dir), '')}`);
    };
    const observer: ZntcPlugin = {
      name: 'observer',
      setup(b) {
        b.onResolve({ filter: /.*/, namespace: 'v' }, (args) => {
          note(`resolve(from ${args.importer})`, args);
        });
        b.onLoad({ filter: /.*/ }, (args) => note('load', args));
        b.onLoad({ filter: /.*/, namespace: 'file' }, (args) => note('load file', args));
        b.onTransform({ filter: /one/, namespace: 'v' }, (args) => {
          note('transform', args);
          return { code: args.code.replace('ONE', 'transformed') };
        });
      },
    };
    const virtual = owns('v', ({ path }) => ({
      contents: path === 'one' ? 'import two from "v:two"; console.log("ONE", two);' : 'TWO',
      loader: path === 'one' ? undefined : 'text',
    }));
    const { printed } = await run('import "v:one";', [observer, virtual]);
    expect(printed).toBe('transformed TWO');
    // Once for build and once for buildSync.
    expect(seen.sort().filter((_, i) => i % 2 === 0)).toEqual([
      'load file /main.js',
      'load file file /main.js',
      'load v one',
      'load v two',
      'resolve(from one) v v:two',
      'transform v one',
    ]);
  });

  test('imports of a virtual module start at resolveDir', async () => {
    const plugin = owns('v', () => ({
      contents: 'import { y } from "./y.js"; import { dep } from "dep"; console.log(y, dep);',
      resolveDir: at('lib'),
    }));
    expect((await run('import "v:sub/one";', [plugin])).printed).toBe('file y dep');
    const beside = owns('v', () => ({ contents: 'import { y } from "./y.js"; console.log(y);' }));
    expect((await run(`import "v:${at('lib/none.js')}";`, [beside])).printed).toBe('file y');
  });

  test('Rollup plugins get an id that tells the namespaces apart', async () => {
    const ids: (string | null | undefined)[] = [];
    const rollup = vitePlugin({
      name: 'rollup',
      resolveId: (_source, importer) => void ids.push(importer),
      load: (id) =>
        id === 'v:one' ? `import ${JSON.stringify(at('x.js'))}; console.log("from rollup");` : null,
    });
    const plugin = owns('v', () => null);
    expect((await run('import "v:one";', [rollup, plugin], {})).printed).toBe('from rollup');
    expect(ids).toContain('v:one');
  });

  test('a module that nobody loads is an error that names it and the plugin', async () => {
    writeFileSync(at('main.js'), 'import "v:one";');
    const plugins = [owns('v', () => null)];
    const { errors } = await build({ entryPoints: [at('main.js')], plugins });
    expect(errors.map((e) => e.text)).toEqual([
      'Plugin "v" failed in load: no onLoad callback returned the contents of this module (v:one)',
    ]);
  });

  test('a rebuild keeps the modules of a namespace', async () => {
    let value = 1;
    writeFileSync(
      at('main.js'),
      'import v from "v:one"; import { y } from "v:two"; console.log(v, y);',
    );
    const plugin = owns('v', ({ path }) => ({
      contents: path === 'one' ? `export default ${value};` : 'export * from "./y.js";',
      resolveDir: at('lib'),
    }));
    let next = Promise.withResolvers<WatchRebuildEvent>();
    const ready = Promise.withResolvers<unknown>();
    const handle = watch({
      entryPoints: [at('main.js')],
      format: 'esm',
      outfile: at('out.js'),
      plugins: [plugin],
      onReady: ready.resolve,
      onRebuild: (event) => next.resolve(event),
    });
    const printed = () =>
      Bun.spawnSync(['node', at('out.js')])
        .stdout.toString()
        .trim();
    try {
      await ready.promise;
      expect(printed()).toBe('1 file y');
      value = 2;
      for (const y of ['new y', 'newer y']) {
        next = Promise.withResolvers();
        writeFileSync(at('lib/y.js'), `export const y = "${y}";`);
        expect(await next.promise).toMatchObject({ success: true });
        expect(printed()).toEndWith(y);
      }
    } finally {
      handle.stop();
    }
  }, 20000);
});
