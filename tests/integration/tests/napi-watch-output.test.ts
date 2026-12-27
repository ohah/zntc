import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, test } from 'bun:test';
import {
  mkdirSync,
  readFileSync,
  realpathSync,
  readdirSync,
  renameSync,
  rmdirSync,
  rmSync,
  unlinkSync,
  writeFileSync,
} from 'node:fs';
import { join, relative } from 'node:path';
import { pathToFileURL } from 'node:url';
import { createContext, runInContext } from 'node:vm';
import {
  build,
  buildSync,
  close,
  init,
  watch,
  type BuildOptions,
  type WatchReadyEvent,
  type WatchRebuildEvent,
} from '../../../packages/core/index';
import { createFixture, runNode } from './helpers';
import { decodeMappings, lookupMapping } from './sourcemap-helpers';

function source(value: string) {
  return `import "./style.css"; export const marker = "${value}";`;
}

async function waitFor<T>(event: Promise<T>, name: string) {
  const timeout = Promise.withResolvers<never>();
  const timer = setTimeout(() => timeout.reject(new Error(`${name} timeout`)), 5000);
  try {
    return await Promise.race([event, timeout.promise]);
  } finally {
    clearTimeout(timer);
  }
}

describe('NAPI watch output publication', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  let entry: string;
  let outdir: string;
  let handle: ReturnType<typeof watch> | undefined;
  let rebuilt: ReturnType<typeof Promise.withResolvers<WatchRebuildEvent>>;

  beforeAll(() => init(process.env.ZNTC_NAPI_PATH));
  afterAll(() => close());
  beforeEach(async () => {
    fixture = await createFixture({
      'app.ts': source('INITIAL'),
      'style.css': '.added { color: tomato; }',
    });
    entry = join(fixture.dir, 'app.ts');
    outdir = join(fixture.dir, 'out');
  });
  afterEach(async () => {
    handle?.stop();
    handle = undefined;
    await fixture.cleanup();
  });

  function start(
    options: Pick<
      BuildOptions,
      | 'splitting'
      | 'outfile'
      | 'outdir'
      | 'entryNames'
      | 'skipInitialOutput'
      | 'sourcemap'
      | 'devMode'
      | 'reactRefresh'
      | 'watchFolders'
      | 'collectModuleCodes'
      | 'emitDiskSourcemap'
      | 'format'
      | 'lazyCompilation'
      | 'polyfills'
      | 'mf'
      | 'logLevel'
      | 'jsxFactory'
      | 'tsconfigPath'
      | 'tsconfigRaw'
      | 'strictExecutionOrder'
    > = {},
  ) {
    const ready = Promise.withResolvers<WatchReadyEvent>();
    rebuilt = Promise.withResolvers<WatchRebuildEvent>();
    handle = watch({
      entryPoints: [entry],
      outdir,
      format: 'esm',
      platform: 'browser',
      ...options,
      onReady: ready.resolve,
      onRebuild: (event) => rebuilt.resolve(event),
    });
    return waitFor(ready.promise, 'onReady');
  }

  function changeFile(path: string, code: string | null) {
    rebuilt = Promise.withResolvers<WatchRebuildEvent>();
    if (code === null) unlinkSync(path);
    else writeFileSync(path, code);
    return waitFor(rebuilt.promise, 'onRebuild');
  }

  function rebuild(code: string) {
    return changeFile(entry, code);
  }

  test('tsconfig watch switches aliases, prefers nearer files and restores the parent after deletion', async () => {
    const root = realpathSync(fixture.dir);
    const src = join(root, 'src');
    mkdirSync(src);
    entry = join(src, 'index.ts');
    writeFileSync(entry, 'import { value } from "alias"; console.log(value);');
    for (const name of ['parent', 'first', 'second'])
      writeFileSync(join(root, name + '.ts'), 'export const value = "CONFIG_' + name + '";');
    const alias = (file: string) =>
      JSON.stringify({ compilerOptions: { paths: { alias: [file + '.ts'] } } });
    const child = join(src, 'tsconfig.json');
    writeFileSync(join(root, 'tsconfig.json'), alias('./parent'));
    const output = () => readFileSync(join(outdir, 'bundle.js'), 'utf8');
    await start({ devMode: true, collectModuleCodes: true });
    expect(output()).toContain('CONFIG_parent');
    for (const [name, data] of [
      ['first', alias('../first')],
      ['second', alias('../second')],
      ['parent', null],
      ['first', alias('../first')],
    ] as const) {
      const event = await changeFile(child, data);
      expect(event).toMatchObject({ success: true, graphChanged: true });
      expect(event.changed).toContain(child);
      expect(output()).toContain('CONFIG_' + name);
    }
  }, 30000);

  test('tsconfig watch tracks missing extends files, removes stale dependencies and preserves explicit JSX', async () => {
    const root = realpathSync(fixture.dir);
    const project = join(root, 'custom.json');
    const base = join(root, 'base.json');
    const other = join(root, 'other.json');
    const config = (factory: string) =>
      JSON.stringify({ compilerOptions: { jsxFactory: factory } });
    writeFileSync(project, '{"extends":"./base.json"}');
    entry = join(root, 'x.tsx');
    writeFileSync(entry, 'console.log(<section />);');
    const output = () => readFileSync(join(outdir, 'bundle.js'), 'utf8');
    await start({ tsconfigPath: project });
    expect(output()).toContain('React.createElement');
    await changeFile(base, config('firstFactory'));
    expect(output()).toContain('firstFactory');
    await changeFile(base, null);
    expect(output()).toContain('React.createElement');
    await changeFile(base, config('secondFactory'));
    expect(output()).toContain('secondFactory');
    writeFileSync(other, config('otherFactory'));
    await changeFile(project, '{"extends":"./other.json"}');
    expect(output()).toContain('otherFactory');
    rebuilt = Promise.withResolvers<WatchRebuildEvent>();
    writeFileSync(base, config('inactiveFactory'));
    expect(await Promise.race([rebuilt.promise, Bun.sleep(250).then(() => null)])).toBeNull();
    const active = await changeFile(other, config('activeFactory'));
    expect(active.changed).not.toContain(base);
    expect(output()).toContain('activeFactory');
    handle?.stop();
    await start({ tsconfigPath: project, jsxFactory: 'customFactory' });
    expect(output()).toContain('customFactory');
    await changeFile(other, config('ignoredFactory'));
    expect(output()).toContain('customFactory');
    handle?.stop();
    await start({ tsconfigPath: project, tsconfigRaw: config('inlineFactory') });
    expect(output()).toContain('inlineFactory');
    writeFileSync(project, config('fileFactory'));
    expect(await Promise.race([rebuilt.promise, Bun.sleep(250).then(() => null)])).toBeNull();
    const edit = await rebuild('console.log(<footer />);');
    expect(edit.success).toBe(true);
    expect(output()).toContain('inlineFactory');
    expect(output()).toContain('footer');
  }, 30000);

  for (const logLevel of ['warning', 'silent'] as const) {
    test(`missing polyfill blocks N-API sync and async worker output (${logLevel})`, async () => {
      const polyfill = join(fixture.dir, 'missing.js');
      writeFileSync(
        entry,
        source('INITIAL') + 'new Worker(new URL("./worker.js", import.meta.url));',
      );
      writeFileSync(join(fixture.dir, 'worker.js'), 'self.postMessage(42);');
      mkdirSync(outdir);
      writeFileSync(join(outdir, 'bundle.js'), 'LAST_GOOD');
      const options: BuildOptions = {
        entryPoints: [entry],
        outdir,
        format: 'esm',
        write: true,
        sourcemap: true,
        polyfills: [polyfill],
        logLevel,
      };
      for (const result of [buildSync(options), await build(options)]) {
        expect(result.hasErrors).toBe(true);
        expect(result.hasBlockingErrors).toBe(true);
        expect(result.outputFiles).toEqual([]);
        expect(result.errors).toHaveLength(1);
        expect(result.errors[0]).toMatchObject({
          code: 'read_error',
          location: { file: polyfill },
        });
      }
      expect(readdirSync(outdir)).toEqual(['bundle.js']);
      expect(readFileSync(join(outdir, 'bundle.js'), 'utf8')).toBe('LAST_GOOD');
    });
  }

  test('auxiliary input protection covers the injected runtime in sync and async builds', async () => {
    const dir = join(fixture.dir, 'node_modules/react-refresh/cjs');
    mkdirSync(dir, { recursive: true });
    const runtime = join(dir, 'react-refresh-runtime.development.js');
    const source = 'exports.tag="ORIGINAL_RUNTIME";';
    writeFileSync(runtime, source);
    const opts: BuildOptions = {
      entryPoints: [entry],
      platform: 'browser',
      devMode: true,
      reactRefresh: true,
      write: true,
      outfile: runtime,
    };
    expect(() => buildSync(opts)).toThrow('would overwrite input file');
    expect(readFileSync(runtime, 'utf8')).toBe(source);
    await expect(build(opts)).rejects.toThrow('would overwrite input file');
    expect(readFileSync(runtime, 'utf8')).toBe(source);
  });

  test('auxiliary input runtime edits, removal and restoration replace the full N-API bundle', async () => {
    const dir = join(fixture.dir, 'node_modules/react-refresh/cjs');
    mkdirSync(dir, { recursive: true });
    const runtime = join(realpathSync(dir), 'react-refresh-runtime.development.js');
    const output = join(outdir, 'bundle.js');
    writeFileSync(runtime, 'exports.tag="RUNTIME_INITIAL";');
    await start({ devMode: true, reactRefresh: true, collectModuleCodes: true });
    expect(readFileSync(output, 'utf8')).toContain('RUNTIME_INITIAL');
    for (const tag of ['RUNTIME_UPDATED', null, 'RUNTIME_RESTORED']) {
      const event = await changeFile(runtime, tag && `exports.tag="${tag}";`);
      expect(event.success).toBe(true);
      expect(event.graphChanged).toBe(true);
      expect(event.changed).toContain(runtime);
      expect(event.outputs).toContain('bundle.js');
      const bundle = readFileSync(output, 'utf8');
      if (tag) expect(bundle).toContain(tag);
      else expect(bundle).not.toContain('RUNTIME_UPDATED');
    }
  }, 20000);

  test('watchFolders discovers a populated missing root, removes it and follows its restoration', async () => {
    const dir = realpathSync(fixture.dir);
    const root = join(dir, 'assets');
    const staging = join(dir, 'staging');
    const file = join(root, 'nested/data.txt');
    mkdirSync(join(staging, 'nested'), { recursive: true });
    writeFileSync(join(staging, 'nested/data.txt'), 'one');
    await start({ watchFolders: [root] });
    renameSync(staging, root);
    expect((await waitFor(rebuilt.promise, 'install populated root')).changed).toEqual([file]);
    expect((await changeFile(file, 'two')).changed).toEqual([file]);
    rebuilt = Promise.withResolvers<WatchRebuildEvent>();
    renameSync(root, staging);
    expect((await waitFor(rebuilt.promise, 'remove populated root')).changed).toEqual([file]);
    rebuilt = Promise.withResolvers<WatchRebuildEvent>();
    writeFileSync(join(staging, 'nested/data.txt'), 'ignored outside root');
    expect(await Promise.race([rebuilt.promise, Bun.sleep(350).then(() => null)])).toBeNull();
    renameSync(staging, root);
    expect((await waitFor(rebuilt.promise, 'restore populated root')).changed).toEqual([file]);
    expect((await changeFile(file, 'three')).changed).toEqual([file]);
  }, 30000);

  test('watchFolders discovers new children after initially missing parent directories appear', async () => {
    const root = join(realpathSync(fixture.dir), 'future/assets');
    const file = join(root, 'data.txt');
    await start({ watchFolders: [relative(process.cwd(), root)] });
    mkdirSync(root, { recursive: true });
    expect(await Promise.race([rebuilt.promise, Bun.sleep(550).then(() => null)])).toBeNull();
    expect((await changeFile(file, 'one')).changed).toEqual([file]);
    expect((await changeFile(file, 'two')).changed).toEqual([file]);
  }, 15000);

  test('watchFolders rebinds nested files with reused names after a directory replacement', async () => {
    const dir = realpathSync(fixture.dir);
    const root = join(dir, 'assets');
    const staging = join(dir, 'staging');
    const file = join(root, 'nested/data.txt');
    for (const path of [root, staging]) {
      mkdirSync(join(path, 'nested'), { recursive: true });
      writeFileSync(join(path, 'nested/data.txt'), path);
    }
    await start({ watchFolders: [root] });
    renameSync(root, join(dir, 'old'));
    renameSync(staging, root);
    expect((await waitFor(rebuilt.promise, 'replace tree')).changed).toEqual([file]);
    expect((await changeFile(file, 'after replacement')).changed).toEqual([file]);
  }, 15000);

  test('watchFolders reports an installed stylesheet already tracked as a missing graph input', async () => {
    const dir = realpathSync(fixture.dir);
    const root = join(dir, 'assets');
    const staging = join(dir, 'staging');
    const sheet = join(root, 'theme.css');
    writeFileSync(join(dir, 'style.css'), '@import "./assets/theme.css";');
    mkdirSync(staging);
    writeFileSync(join(staging, 'theme.css'), '.theme { color: green }');
    const ready = await start({ watchFolders: [root] });
    expect(ready.cssModules).not.toContain(sheet);
    renameSync(staging, root);
    const installed = await waitFor(rebuilt.promise, 'install missing graph input');
    expect(installed.changed).toEqual([sheet]);
    expect(installed.cssModules).toContain(sheet);
    expect((await changeFile(sheet, '.theme { color: blue }')).changed).toEqual([sheet]);
  }, 15000);

  test('watchFolders updates subscriptions when the same path switches between file and directory', async () => {
    const root = join(realpathSync(fixture.dir), 'assets');
    const path = join(root, 'item');
    const child = join(path, 'child.txt');
    mkdirSync(root);
    writeFileSync(path, 'original');
    await start({ watchFolders: [root] });
    unlinkSync(path);
    mkdirSync(path);
    expect((await waitFor(rebuilt.promise, 'file replaced by directory')).changed).toEqual([path]);
    expect((await changeFile(child, 'created')).changed).toEqual([child]);
    expect((await changeFile(child, null)).changed).toEqual([child]);
    rebuilt = Promise.withResolvers<WatchRebuildEvent>();
    rmdirSync(path);
    writeFileSync(path, 'original');
    expect((await waitFor(rebuilt.promise, 'directory replaced by file')).changed).toEqual([path]);
    expect((await changeFile(path, 'edited')).changed).toEqual([path]);
  }, 30000);

  test('auxiliary input from watchFolders survives successive graph rebuilds', async () => {
    const root = join(realpathSync(fixture.dir), 'extra');
    mkdirSync(root);
    const external = join(root, 'external.json');
    writeFileSync(external, '0');
    await start({ watchFolders: [root] });
    for (const contents of ['1', '2', '3']) {
      const event = await changeFile(external, contents);
      expect(event.success).toBe(true);
      expect(event.changed).toContain(external);
    }
  }, 20000);

  for (const devMode of [false, true]) {
    test(`restoring a preferred package entry replaces the fallback (devMode=${devMode})`, async () => {
      const dir = join(realpathSync(fixture.dir), 'node_modules/probe');
      mkdirSync(dir, { recursive: true });
      const preferred = join(dir, 'esm.js');
      const esm = 'export const value="ESM_SELECTED";';
      writeFileSync(entry, 'import {value} from "probe";console.log(value);');
      writeFileSync(join(dir, 'package.json'), '{"module":"./esm.js","main":"./main.cjs"}');
      writeFileSync(join(dir, 'main.cjs'), 'module.exports={value:"MAIN_SELECTED"};');
      writeFileSync(preferred, esm);
      const output = join(outdir, 'bundle.js');
      await start({ devMode, collectModuleCodes: devMode });
      expect(readFileSync(output, 'utf8')).toContain('ESM_SELECTED');
      for (const code of [null, esm, null, esm]) {
        const event = await changeFile(preferred, code);
        expect(event.success).toBe(true);
        expect(event.changed).toContain(preferred);
        const bundle = readFileSync(output, 'utf8');
        expect(bundle).toContain(code ? 'ESM_SELECTED' : 'MAIN_SELECTED');
        expect(bundle).not.toContain(code ? 'MAIN_SELECTED' : 'ESM_SELECTED');
      }
    }, 25000);
  }

  test('auxiliary input changes invalidate cached entry selection and package metadata', async () => {
    const dir = join(fixture.dir, 'node_modules/probe');
    mkdirSync(dir, { recursive: true });
    const pkg = join(dir, 'package.json');
    const output = join(outdir, 'bundle.js');
    const both = '{"main":"./main.cjs","module":"./esm.js"}';
    const values = ['MAIN_SELECTED', 'ESM_SELECTED', 'INDEX_SELECTED'];
    const selected = () => {
      const text = readFileSync(output, 'utf8');
      return values.filter((value) => text.includes(value));
    };
    writeFileSync(entry, 'import {value} from "probe";console.log(value);');
    writeFileSync(pkg, both);
    writeFileSync(join(dir, 'main.cjs'), 'module.exports={value:"MAIN_SELECTED"};');
    writeFileSync(join(dir, 'esm.js'), 'export const value="ESM_SELECTED";');
    writeFileSync(join(dir, 'index.js'), 'export const value="INDEX_SELECTED";');
    await start({ devMode: true, collectModuleCodes: true });
    expect(selected()).toEqual(['ESM_SELECTED']);
    for (const [manifest, value] of [
      ['{"main":"./main.cjs"}', 'MAIN_SELECTED'],
      [both, 'ESM_SELECTED'],
      [null, 'INDEX_SELECTED'],
      ['{"module":"./esm.js"}', 'ESM_SELECTED'],
    ] as const) {
      expect(await changeFile(pkg, manifest)).toMatchObject({ success: true, graphChanged: true });
      expect(selected()).toEqual([value]);
    }
  }, 20000);

  test('auxiliary input follows nearest local package metadata through deletion and restoration', async () => {
    const dir = join(realpathSync(fixture.dir), 'src');
    mkdirSync(dir);
    const nested = join(dir, 'package.json');
    writeFileSync(join(fixture.dir, 'package.json'), '{"sideEffects":true}');
    writeFileSync(entry, 'import "./src/side.js"; console.log("MAIN");');
    writeFileSync(join(dir, 'side.js'), 'console.log("LOCAL_SIDE_EFFECT");');
    writeFileSync(nested, '{"sideEffects":false}');
    const output = join(outdir, 'bundle.js');
    await start();
    expect(readFileSync(output, 'utf8')).not.toContain('LOCAL_SIDE_EFFECT');
    for (const manifest of [null, '{"sideEffects":false}']) {
      const event = await changeFile(nested, manifest);
      expect(event).toMatchObject({ success: true, graphChanged: true });
      expect(event.changed).toContain(nested);
      expect(readFileSync(output, 'utf8').includes('LOCAL_SIDE_EFFECT')).toBe(manifest === null);
    }
  }, 20000);

  test('CSS subscriptions never inject missing candidates or worker-only styles into the page', async () => {
    const root = realpathSync(fixture.dir);
    const page = join(root, 'style.css');
    writeFileSync(page, '@import "./missing.css"; .foo{ color: red; }');
    writeFileSync(join(root, 'worker.js'), 'import "./worker.css";self.postMessage(1);');
    writeFileSync(join(root, 'worker.css'), '.worker{color: blue}');
    writeFileSync(entry, source('PAGE') + 'new Worker(new URL("./worker.js", import.meta.url));');
    const cold = buildSync({
      entryPoints: [entry],
      platform: 'browser',
      format: 'esm',
      write: false,
    });
    expect(cold.modulePaths).toEqual(
      expect.arrayContaining([page, join(root, 'worker.css'), join(root, 'missing.css')]),
    );
    expect(cold.cssModules).toEqual([page]);
    const ready = await start();
    expect(ready.cssModules).toEqual([page]);
    const created = await changeFile(join(root, 'missing.css'), '.now{color:green}');
    expect(created.success).toBe(true);
    expect(created.cssModules?.toSorted()).toEqual([page, join(root, 'missing.css')].sort());
    const deleted = await changeFile(join(root, 'missing.css'), null);
    expect(deleted.cssModules).toEqual([page]);
  }, 20000);

  test('watchFolders ignore their own output and discover subfolders with similar names to skipped paths', async () => {
    const root = realpathSync(fixture.dir);
    const nested = join(root, 'my_node_modules_docs');
    mkdirSync(nested);
    await start({ watchFolders: [fixture.dir] });
    await Bun.sleep(300);
    const external = join(nested, 'extra.json');
    writeFileSync(external, '1');
    const added = await waitFor(rebuilt.promise, 'added');
    expect(added.changed).toEqual([external]);
    const fresh = Promise.withResolvers<WatchRebuildEvent>();
    rebuilt = fresh;
    await Bun.sleep(300);
    unlinkSync(external);
    expect((await waitFor(fresh.promise, 'deleted')).changed).toEqual([external]);
  }, 15000);

  test('polyfill creation, edits, deletion and identical restoration require a full reload', async () => {
    const polyfill = join(fixture.dir, 'prelude.js');
    const output = join(outdir, 'bundle.js');
    mkdirSync(outdir);
    writeFileSync(output, 'LAST_GOOD');
    const ready = await start({
      polyfills: [polyfill],
      devMode: true,
      collectModuleCodes: true,
      logLevel: 'silent',
    });
    expect(ready.hasBlockingErrors).toBe(true);
    expect(ready.errors?.some((e) => e.file === polyfill)).toBe(true);
    expect(ready.error).toContain(polyfill);
    expect(ready.outputs ?? []).toEqual([]);
    expect(ready.outputError).toBeUndefined();
    expect(readFileSync(output, 'utf8')).toBe('LAST_GOOD');
    const publish = async (token: string) => {
      const event = await changeFile(polyfill, `globalThis.prelude = "${token}";`);
      expect(event.success).toBe(true);
      expect(event.graphChanged).toBe(true);
      expect(event.changed).toContain(polyfill);
      expect(event.outputs).toContain('bundle.js');
      expect(event.updates).toBeUndefined();
      expect(readFileSync(output, 'utf8')).toContain(token);
    };
    await publish('CREATED');
    await publish('EDITED');
    const good = readFileSync(output, 'utf8');
    const removed = await changeFile(polyfill, null);
    expect(removed.success).toBe(false);
    expect(removed.errors?.some((e) => e.file === polyfill)).toBe(true);
    expect(removed.error).toContain(polyfill);
    expect(removed.outputError).toBeUndefined();
    expect(removed.outputs ?? []).toEqual([]);
    expect(removed.assets).toBeUndefined();
    expect(readFileSync(output, 'utf8')).toBe(good);
    await publish('EDITED');
  }, 20000);

  for (const extension of ['js', 'ts']) {
    test(`a worker-only dependency edit updates the emitted URL in app.${extension}`, async () => {
      entry = join(fixture.dir, 'app.' + extension);
      const dep = join(fixture.dir, 'dep.js');
      writeFileSync(dep, 'export const value = "WORKER_OLD";');
      writeFileSync(
        join(fixture.dir, 'worker.js'),
        'import {value} from "./dep.js"; self.postMessage(value);',
      );
      const launch = 'new Worker(new URL("./worker.js", import.meta.url), {type:"module"});';
      // Cover the strict function body in a JS wrapper and an unwrapped TS entry.
      const strictExecutionOrder = extension === 'js';
      writeFileSync(
        entry,
        strictExecutionOrder ? `export function launch(){ ${launch} } launch();` : launch,
      );
      const ready = await start({ devMode: true, collectModuleCodes: true, strictExecutionOrder });
      // The page is in another folder than the bundle, and a module script is no currentScript.
      const page = join(fixture.dir, 'page.mjs');
      writeFileSync(
        page,
        `globalThis.document = { currentScript: null, baseURI: 'http://localhost/docs/page/' };
        globalThis.Worker = class { constructor(url) { console.log(String(url)); process.exit(); } };
        await import(${JSON.stringify(join(outdir, 'bundle.js'))});`,
      );
      const workerAddress = async () => (await runNode(page)).stdout;
      const addressOf = (file: string) => pathToFileURL(realpathSync(join(outdir, file))).href;
      const oldWorker = ready.outputs?.find((path) => path.endsWith('.js') && path !== 'bundle.js');
      expect(oldWorker).toBeDefined();
      expect(await workerAddress()).toBe(addressOf(oldWorker!));
      const event = await changeFile(dep, 'export const value = "WORKER_NEW";');
      expect(event.success).toBe(true);
      expect(event.graphChanged).toBe(true);
      expect(event.outputs).toContain('bundle.js');
      const newWorker = event.assets?.find((path) => path.endsWith('.js'));
      expect(newWorker).toBeDefined();
      expect(newWorker).not.toBe(oldWorker);
      expect(readFileSync(join(outdir, newWorker!), 'utf8')).toContain('WORKER_NEW');
      expect(await workerAddress()).toBe(addressOf(newWorker!));
    }, 10000);
  }

  test('an edit only in a nested worker changes both parent URLs and forces a full reload', async () => {
    const leaf = join(fixture.dir, 'leaf.js');
    writeFileSync(entry, 'new Worker(new URL("./parent.js", import.meta.url));');
    writeFileSync(
      join(fixture.dir, 'parent.js'),
      'new Worker(new URL("./leaf.js", import.meta.url));',
    );
    writeFileSync(leaf, 'self.postMessage("OLD");');
    const ready = await start({ devMode: true, collectModuleCodes: true });
    const initial = ready.outputs?.find((path) => path.startsWith('parent-'));
    expect(initial).toBeDefined();
    const event = await changeFile(leaf, 'self.postMessage("NEW");');
    expect(event.success).toBe(true);
    expect(event.graphChanged).toBe(true);
    expect(event.changed).toContain(realpathSync(leaf));
    const parent = event.assets?.find((path) => path.startsWith('parent-'));
    const child = event.assets?.find((path) => path.startsWith('leaf-'));
    expect(parent).toBeDefined();
    expect(parent).not.toBe(initial);
    expect(child).toBeDefined();
    expect(readFileSync(join(outdir, 'bundle.js'), 'utf8')).toContain(parent!);
    expect(readFileSync(join(outdir, parent!), 'utf8')).toContain(child!);
    expect(readFileSync(join(outdir, child!), 'utf8')).toContain('NEW');
  }, 10000);

  test('a missing nested worker is retried on creation and identical restoration', async () => {
    const leaf = join(fixture.dir, 'leaf.js');
    const code = 'self.postMessage("RESTORED");';
    writeFileSync(entry, 'new Worker(new URL("./parent.js", import.meta.url));');
    writeFileSync(
      join(fixture.dir, 'parent.js'),
      'new Worker(new URL("./leaf.js", import.meta.url));',
    );
    const ready = await start({ devMode: true, collectModuleCodes: true, logLevel: 'silent' });
    expect(ready.hasBlockingErrors).toBe(true);
    expect(ready.outputs ?? []).toEqual([]);
    const created = await changeFile(leaf, code);
    expect(created.success).toBe(true);
    expect(created.graphChanged).toBe(true);
    const output = join(outdir, 'bundle.js');
    const published = readFileSync(output, 'utf8');
    const deleted = await changeFile(leaf, null);
    expect(deleted.success).toBe(false);
    expect(deleted.outputError).toBeUndefined();
    expect(deleted.outputs ?? []).toEqual([]);
    expect(readFileSync(output, 'utf8')).toBe(published);
    const restored = await changeFile(leaf, code);
    expect(restored.success).toBe(true);
    expect(restored.graphChanged).toBe(true);
    expect(restored.outputs).toContain('bundle.js');
    expect(readFileSync(output, 'utf8')).toBe(published);
  }, 15000);

  test('a missing MF manifest is watched through creation, rejection and repair', async () => {
    const manifest = join(fixture.dir, 'mf-manifest.json');
    writeFileSync(entry, 'import("app/Widget").then(console.log);');
    const ready = await start({
      splitting: true,
      mf: { name: 'host', remotes: { app: 'app@' + manifest } },
    });
    expect(ready.errors ?? []).toEqual([]);
    const output = join(outdir, 'app.js');
    const published = readFileSync(output, 'utf8');
    expect(published).toContain('__mfGuardedLoad');
    const rejected = await changeFile(manifest, '{"name":"app","exposes":[],"shared":[]}');
    expect(rejected.success).toBe(false);
    expect(rejected.error).toContain('MfHostExposeMissing');
    expect(readFileSync(output, 'utf8')).toBe(published);
    const repaired = await changeFile(
      manifest,
      '{"name":"app","exposes":[{"name":"./Widget"}],"shared":[]}',
    );
    expect(repaired.success).toBe(true);
    expect(repaired.graphChanged).toBe(true);
    expect(repaired.changed).toContain(manifest);
    expect(repaired.outputs).toContain('app.js');
  }, 15000);

  function expectWriteFailure(event: WatchRebuildEvent) {
    expect(event.success).toBe(false);
    expect(event.outputError).toMatch(/\S/);
    expect(event.error).toMatch(/\S/);
    expect(event.assets).toBeUndefined();
  }

  function expectPublished(event: WatchRebuildEvent, js: string) {
    expect(event.success).toBe(true);
    expect(event.error).toBeUndefined();
    expect(event.outputError).toBeUndefined();
    expect(event.errors ?? []).toEqual([]);
    expect(event.assets).toEqual(['app.css']);
    expect(readFileSync(join(outdir, js), 'utf8')).toContain('RECOVERED');
    expect(readFileSync(join(outdir, 'app.css'), 'utf8')).toContain('tomato');
  }

  test('ready and rebuild callbacks see files already on disk', async () => {
    const ready = await start();
    expect(ready.outputError).toBeUndefined();
    expect(ready.outputs?.slice().sort()).toEqual(['app.css', 'bundle.js']);
    expect(readFileSync(join(outdir, 'bundle.js'), 'utf8')).toContain('INITIAL');
    expect(readFileSync(join(outdir, 'app.css'), 'utf8')).toContain('tomato');
    expectPublished(await rebuild(source('RECOVERED')), 'bundle.js');
  });

  test('an explicit outfile keeps its assets and map beside the entry', async () => {
    const outfile = join(outdir, 'renamed.js');
    const ready = await start({
      outfile,
      outdir: undefined,
      sourcemap: true,
      emitDiskSourcemap: true,
    });
    expect(ready.outputError).toBeUndefined();
    expect(readFileSync(outfile, 'utf8')).toContain('INITIAL');
    expect(JSON.parse(readFileSync(outfile + '.map', 'utf8')).version).toBe(3);
    expect(readFileSync(join(outdir, 'app.css'), 'utf8')).toContain('tomato');
    expectPublished(await rebuild(source('RECOVERED')), 'renamed.js');
  });

  test('a relative template outside outdir reports a write error without creating files', async () => {
    const ready = await start({ splitting: true, entryNames: '../outside/[name]' });
    expect(ready.outputError).toBe('InvalidOutputPath');
    expect(ready.outputs ?? []).toEqual([]);
    expect(() => readFileSync(join(fixture.dir, 'outside', 'app.js'))).toThrow();
  });

  test('skipInitialOutput leaves prebuilt JS and CSS intact without reporting a failure', async () => {
    mkdirSync(outdir);
    for (const file of ['bundle.js', 'app.css']) writeFileSync(join(outdir, file), 'PREBUILT');
    const ready = await start({ skipInitialOutput: true });
    expect(ready.outputError).toBeUndefined();
    expect(ready.outputs?.slice().sort()).toEqual(['app.css', 'bundle.js']);
    for (const file of ['bundle.js', 'app.css']) {
      expect(readFileSync(join(outdir, file), 'utf8')).toBe('PREBUILT');
    }
  });

  for (const [name, options] of [
    ['plain', {}],
    ['minify', { minify: true }],
    ['minifySyntax', { minifySyntax: true }],
    ['minify and splitting', { minify: true, splitting: true }],
    ['React Native', { platform: 'react-native', format: 'iife' }],
  ] as const) {
    test(`every rebuild writes what a new build writes (${name})`, async () => {
      // Adjacent declarations are joined in the output, and a namespace that is used as an
      // object looks up every export of the file it comes from.
      const leaf = (value: string) =>
        `export const a = 1; export const b = '${value}'; let c = 0; let d = 1;
         export const count = () => [c++, d++];`;
      const user = (value: string) =>
        `import { leaf } from './barrel'; import * as all from './leaf';
         console.log(leaf.a, Object.keys(leaf), Object.keys(all), '${value}');
         ${'splitting' in options ? "import('./later').then((m) => console.log(m.later));" : ''}`;
      const files = {
        'app.ts': user('USER_0'),
        'leaf.ts': leaf('LEAF_0'),
        'barrel.ts': "export * as leaf from './leaf';",
        'later.ts': "export { b as later } from './leaf';",
      };
      const save = (changed: Partial<typeof files>) => {
        for (const [file, code] of Object.entries(changed)) {
          writeFileSync(join(fixture.dir, file), code);
        }
      };
      save(files);
      const shared = { entryPoints: [entry], entryNames: '[name]', ...options };
      const read = (dir: string) =>
        Object.fromEntries(
          readdirSync(dir)
            .sort()
            .map((file) => [file, readFileSync(join(dir, file), 'utf8')]),
        );
      const ready = Promise.withResolvers<WatchReadyEvent>();
      const events: WatchRebuildEvent[] = [];
      handle = watch({
        ...shared,
        outdir,
        onReady: ready.resolve,
        onRebuild: (event) => events.push(event),
      });
      await waitFor(ready.promise, 'ready');
      let round = 0;
      for (const changed of [
        { 'app.ts': user('USER_1') },
        { 'app.ts': user('USER_2') },
        { 'leaf.ts': leaf('LEAF_3') },
        { 'leaf.ts': leaf('LEAF_4') },
        { 'app.ts': user('USER_5'), 'leaf.ts': leaf('LEAF_5') },
        { 'app.ts': user('USER_6') },
      ]) {
        save(changed);
        const fresh = join(fixture.dir, `fresh-${round++}`);
        await build({ ...shared, outdir: fresh, write: true });
        const expected = read(fresh);
        // Files with the hash of an earlier save stay in the folder.
        const written = () =>
          Object.fromEntries(Object.entries(read(outdir)).filter(([file]) => file in expected));
        // Files that are saved one after the other can arrive as two rebuilds.
        for (let i = 0; i < 250; i++) {
          if (events.some((event) => !event.success)) break;
          if (Bun.deepEquals(written(), expected)) break;
          await Bun.sleep(20);
        }
        expect(events.filter((event) => !event.success)).toEqual([]);
        expect(written()).toEqual(expected);
      }
    });
  }

  // Variables with the same name are numbered in the order of the files.
  test.each([
    ['plain', {}],
    ['minify', { minify: true }],
    ['development', { devMode: true }],
    ['React Native', { platform: 'react-native' }],
  ] as const)('files trade the numbers of their variables (%s)', async (_, options) => {
    const file = (name: string, ...imports: string[]) =>
      `${imports.map((from) => `import './${from}';`).join('')}
        function same() { return '${name}'; } globalThis.reads.push(() => '${name}=' + same());`;
    const files = { a: file('a', 'c'), b: file('b', 'd', 'c'), c: file('c'), d: file('d') };
    for (const [name, code] of Object.entries(files)) {
      writeFileSync(join(fixture.dir, `${name}.js`), code);
    }
    writeFileSync(entry, "import './a'; import './b';");
    await start({ format: 'iife', ...options });
    const run = () => {
      const page = createContext({ reads: [] });
      runInContext(readFileSync(join(outdir, 'bundle.js'), 'utf8'), page);
      return runInContext('reads.map((read) => read()).sort().join()', page);
    };
    expect(run()).toBe('a=a,b=b,c=c,d=d');
    expect(await changeFile(join(fixture.dir, 'a.js'), file('a'))).toMatchObject({ success: true });
    expect(run()).toBe('a=a,b=b,c=c,d=d');
  });

  test.each([
    ['plain', {}],
    ['minify', { minify: true }],
    ['development', { devMode: true }],
    ['React Native', { platform: 'react-native' }],
  ] as const)('a barrel sends its importers somewhere else (%s)', async (_, options) => {
    for (const [file, code] of Object.entries({
      'main.js': "import './screen'; import './b'; import './c.cjs';",
      'a.js': "export let first = 'a'; export let other = 'other';",
      'b.js': "export let second = 'b';",
      'c.cjs': "exports.third = 'c';",
      'index.js': "export { first as value, other } from './a';",
      'screen.js':
        "import { value, other } from './index'; globalThis.show = () => [value, other];",
    })) {
      writeFileSync(join(fixture.dir, file), code);
    }
    writeFileSync(entry, "import './main';");
    await start({ format: 'iife', ...options });
    const run = () => {
      const page = createContext({});
      runInContext(readFileSync(join(outdir, 'bundle.js'), 'utf8'), page);
      return runInContext('show().join()', page);
    };
    expect(run()).toBe('a,other');
    for (const [code, shown] of [
      ["{ third as value } from './c.cjs'; export { other } from './a';", 'c'],
      ["{ second as value } from './b'; export { other } from './a';", 'b'],
      ["{ first as value, other } from './a';", 'a'],
      ["{ other as value, other } from './a';", 'other'],
    ] as const) {
      const event = await changeFile(join(fixture.dir, 'index.js'), `export ${code}`);
      expect(event).toMatchObject({ success: true });
      expect(run()).toBe(`${shown},other`);
    }
  });

  test.each([
    ['one file', {}],
    ['splitting', { splitting: true }],
    ['preserveModules', { preserveModules: true }],
  ] as const)('a file can leave and come back (%s)', async (_, options) => {
    // require() of an ES module needs a helper that belongs to the first such file. While that
    // file is away, the next one owns the helper.
    const files = {
      a: "import { c } from './c'; export const a = 1 + c;",
      b: 'export const b = 2;',
      c: 'export const c = 3;',
    };
    for (const [name, code] of Object.entries(files)) {
      writeFileSync(join(fixture.dir, `${name}.js`), code);
    }
    const use = (...names: string[]) =>
      names.map((name) => `console.log(require('./${name}'), '${names.length}');`).join('\n');
    writeFileSync(entry, use('a', 'b'));
    const shared = {
      entryPoints: [entry],
      entryNames: '[name]',
      format: 'esm',
      ...options,
    } as const;
    const to = (dir: string) =>
      Object.keys(options).length ? { outdir: dir } : { outfile: join(dir, 'app.js') };
    const ready = Promise.withResolvers<WatchReadyEvent>();
    handle = watch({
      ...shared,
      ...to(outdir),
      onReady: ready.resolve,
      onRebuild: (event) => rebuilt.resolve(event),
    });
    await waitFor(ready.promise, 'ready');
    // A file that is only imported needs no wrapper, and neither does what it imports.
    const imports = "import { a } from './a';";
    for (const code of [
      use('b'),
      use('a', 'b'),
      use('a'),
      use('a', 'b'),
      `${imports} console.log(a, require('./b'));`,
      `${imports} import { b } from './b'; console.log(a, b);`,
      use('a', 'b'),
    ]) {
      const event = await changeFile(entry, code);
      expect(event).toMatchObject({ success: true });
      const fresh = join(fixture.dir, 'fresh');
      rmSync(fresh, { recursive: true, force: true });
      await build({ ...shared, ...to(fresh), write: true });
      expect(readFileSync(join(outdir, 'app.js'), 'utf8')).toBe(
        readFileSync(join(fresh, 'app.js'), 'utf8'),
      );
    }
  });

  test('a module-only HMR update does not replace the full bundle with the runtime alone', async () => {
    await start({ devMode: true, collectModuleCodes: true });
    const file = join(outdir, 'bundle.js');
    const initial = readFileSync(file, 'utf8');
    expect(initial).toContain('INITIAL');
    const event = await rebuild(source('HMR_CHANGE'));
    expect(event.success).toBe(true);
    expect(event.outputError).toBeUndefined();
    expect(event.updates?.some((update) => update.code.includes('HMR_CHANGE'))).toBe(true);
    const onDisk = readFileSync(file, 'utf8');
    expect(onDisk.includes('INITIAL')).toBe(true);
    expect(onDisk).toBe(initial);
  });

  test('a disabled disk source map is never opened for writing', async () => {
    const mapPath = join(outdir, 'bundle.js.map');
    mkdirSync(mapPath, { recursive: true });
    const ready = await start({ sourcemap: true, emitDiskSourcemap: false });
    expect(ready.outputError).toBeUndefined();
    expectPublished(await rebuild(source('RECOVERED')), 'bundle.js');
    rmdirSync(mapPath);
  });

  test('the source map of an update points at the lines of the file', async () => {
    await start({ devMode: true, collectModuleCodes: true, sourcemap: true });
    const { updates } = await rebuild(`\n\n${source('MOVED')}\nexport const last = 'LAST_LINE';`);
    const { id, code } = updates!.find((update) => update.code.includes('MOVED'))!;
    const mappings = decodeMappings(JSON.parse(handle!.getHmrSourceMap(id)!).mappings);
    const lines = code.split('\n');
    for (const [text, srcLine] of [
      ['MOVED', 2],
      ['LAST_LINE', 3],
    ] as const) {
      const line = lines.findIndex((other) => other.includes(text));
      expect(lookupMapping(mappings, line, lines[line]!.indexOf(text))?.srcLine).toBe(srcLine);
    }
  });

  test('unpublished HMR updates cannot replace the last served source maps', async () => {
    await start({ devMode: true, collectModuleCodes: true, sourcemap: true });
    const published = await rebuild(source('PUBLISHED_DELTA'));
    const moduleId = published.updates?.find((item) => item.code.includes('PUBLISHED_DELTA'))?.id;
    if (!handle || !moduleId) throw new Error('Missing published HMR update');
    const bundleMap = handle.getBundleSourceMap();
    const moduleMap = handle.getHmrSourceMap(moduleId);
    expect(bundleMap).toContain('INITIAL');
    expect(moduleMap).toContain('PUBLISHED_DELTA');

    const css = join(outdir, 'app.css');
    unlinkSync(css);
    mkdirSync(css);
    const failed = await rebuild(source('UNPUBLISHED_DELTA'));
    expectWriteFailure(failed);
    expect(handle.getBundleSourceMap()).toBe(bundleMap);
    expect(handle.getHmrSourceMap(moduleId)).toBe(moduleMap);

    rmdirSync(css);
    const recovered = await rebuild(source('RECOVERED'));
    expectPublished(recovered, 'bundle.js');
    expect(recovered.graphChanged).toBe(true);
    expect(handle.getBundleSourceMap()).toContain('RECOVERED');
    expect(handle.getHmrSourceMap(moduleId)).toContain('RECOVERED');
  });

  for (const splitting of [false, true]) {
    test(`outdir is a file, then becomes writable (splitting=${splitting})`, async () => {
      writeFileSync(outdir, 'NOT A DIRECTORY');
      const ready = await start({ splitting });
      const failed = await rebuild(source('BLOCKED'));
      expect(readFileSync(outdir, 'utf8')).toBe('NOT A DIRECTORY');
      unlinkSync(outdir);
      const recovered = await rebuild(source('RECOVERED'));

      expect(ready.hasBlockingErrors).not.toBe(true);
      expect(ready.outputError).toMatch(/\S/);
      expect(ready.outputs ?? []).toEqual([]);
      expect(ready.errors ?? []).toEqual([]);
      expectWriteFailure(failed);
      expect(failed.errors ?? []).toEqual([]);
      expectPublished(recovered, splitting ? 'app.js' : 'bundle.js');
    });
  }

  for (const file of ['app.css', 'bundle.js.map']) {
    test(`a collision on ${file} alone fails publication and permits retry`, async () => {
      const ready = await start({ sourcemap: true });
      expect(ready.outputError).toBeUndefined();
      const path = join(outdir, file);
      // A directory at the exact output path fails even when the process runs as root.
      unlinkSync(path);
      mkdirSync(path);
      const failed = await rebuild(source('BLOCKED'));
      rmdirSync(path);
      const recovered = await rebuild(source('RECOVERED'));
      expectWriteFailure(failed);
      expectPublished(recovered, 'bundle.js');
      const map = JSON.parse(readFileSync(join(outdir, 'bundle.js.map'), 'utf8'));
      expect(map.version).toBe(3);
    });
  }

  test('compiler diagnostics survive a write failure and do not stop the watcher', async () => {
    const missing = 'import "./missing-module"; ';
    writeFileSync(entry, missing + source('INITIAL'));
    writeFileSync(outdir, 'NOT A DIRECTORY');
    const ready = await start();
    const failed = await rebuild(missing + source('BLOCKED'));
    unlinkSync(outdir);
    const partial = await rebuild(missing + source('PARTIAL'));
    const recovered = await rebuild(source('RECOVERED'));

    expect(ready.outputError).toMatch(/\S/);
    expectWriteFailure(failed);
    for (const event of [ready, failed, partial]) {
      expect(event.errors?.some((error) => error.message.includes('Cannot resolve'))).toBe(true);
    }
    expect(partial.success).toBe(true);
    expect(partial.outputError).toBeUndefined();
    expectPublished(recovered, 'bundle.js');
  });

  for (const lazy of [false, true]) {
    test(`missing exports preserve the previous files until a complete recovery (lazy=${lazy})`, async () => {
      const js = lazy ? 'app.js' : 'bundle.js';
      const file = join(outdir, js);
      const css = join(outdir, 'app.css');
      const code = (name: string, value: string) =>
        `import { ${name} } from "./dep"; console.log(${name}); ${source(value)}`;
      writeFileSync(join(fixture.dir, 'dep.ts'), 'export const present = 42;');
      writeFileSync(entry, code('absent', 'INVALID_INITIAL'));
      mkdirSync(outdir);
      writeFileSync(file, 'LAST_GOOD_JS');
      writeFileSync(css, 'LAST_GOOD_CSS');
      const ready = await start({
        devMode: true,
        collectModuleCodes: true,
        sourcemap: true,
        splitting: lazy,
        lazyCompilation: lazy,
        format: lazy ? 'iife' : 'esm',
      });
      expect(ready.hasBlockingErrors).toBe(true);
      expect(ready.outputError).toBeUndefined();
      expect(ready.errors?.some((e) => e.message.includes('No matching export "absent"'))).toBe(
        true,
      );
      expect(ready.outputs ?? []).toEqual([]);
      if (!lazy) expect(handle!.getBundleSourceMap()).toBeNull();
      expect(readFileSync(file, 'utf8')).toBe('LAST_GOOD_JS');
      expect(readFileSync(css, 'utf8')).toBe('LAST_GOOD_CSS');

      const failed = await rebuild(code('absent', 'INVALID_REBUILD'));
      expect(failed.success).toBe(false);
      expect(failed.outputError).toBeUndefined();
      expect(failed.errors?.some((e) => e.message.includes('No matching export "absent"'))).toBe(
        true,
      );
      expect(failed.assets).toBeUndefined();
      expect(failed.outputs ?? []).toEqual([]);
      if (!lazy) expect(handle!.getBundleSourceMap()).toBeNull();
      expect(readFileSync(file, 'utf8')).toBe('LAST_GOOD_JS');
      expect(readFileSync(css, 'utf8')).toBe('LAST_GOOD_CSS');

      const recovered = await rebuild(code('present', 'RECOVERED'));
      expectPublished(recovered, js);
      expect(recovered.graphChanged).toBe(true);
      expect(recovered.outputs).toContain(js);
      if (!lazy) expect(handle!.getBundleSourceMap()).toContain('RECOVERED');

      // A new failure after a successful publication must preserve that generation.
      const lastGood = readFileSync(file, 'utf8');
      const brokenAgain = await rebuild(code('absent', 'INVALID_AFTER_RECOVERY'));
      expect(brokenAgain.success).toBe(false);
      expect(brokenAgain.outputError).toBeUndefined();
      expect(brokenAgain.assets).toBeUndefined();
      expect(readFileSync(file, 'utf8')).toBe(lastGood);
      if (!lazy) expect(handle!.getBundleSourceMap()).toContain('RECOVERED');
    });
  }
});
