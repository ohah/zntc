import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, test } from 'bun:test';
import { mkdirSync, readFileSync, rmdirSync, unlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import {
  close,
  init,
  watch,
  type BuildOptions,
  type WatchReadyEvent,
  type WatchRebuildEvent,
} from '../../../packages/core/index';
import { createFixture } from './helpers';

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
      | 'collectModuleCodes'
      | 'emitDiskSourcemap'
      | 'format'
      | 'lazyCompilation'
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

  function rebuild(code: string) {
    rebuilt = Promise.withResolvers<WatchRebuildEvent>();
    writeFileSync(entry, code);
    return waitFor(rebuilt.promise, 'onRebuild');
  }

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
