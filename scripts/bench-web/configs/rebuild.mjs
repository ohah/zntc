// rebuild.mjs <bundler>: builds, then changes one file again and again and builds after each change,
// all in this process. Each bundler does it in the way that its documentation names for this.
// Prints @@{ first, again, how }.
import * as fs from 'node:fs';
import { join } from 'node:path';
import { settings, TARGET } from './settings.mjs';

const { edit, out, entries, sourcemap, html, library, root } = settings;
const original = fs.readFileSync(edit.file, 'utf8');
const wait = (ms) => new Promise((done) => setTimeout(done, ms));
const change = (value) => {
  const next = edit.to.replace('$', value);
  fs.writeFileSync(
    edit.file,
    original.replace(edit.from, () => next),
  );
};
/** For bundlers that watch: a function that waits for the end of the next build. */
function builds() {
  let end;
  let failed;
  return {
    done: () => end?.(),
    fail: (error) => failed?.(error),
    next: () =>
      new Promise((done, fail) => {
        end = done;
        failed = fail;
      }),
  };
}

/** Each returns { again: builds after a change, how, close? } and has built once. `watches`: the
 *  change starts the build. */
const BUNDLERS = {
  async esbuild() {
    const { context } = await import('esbuild');
    const { options } = await import('./esbuild.mjs');
    const own = await context(options);
    await own.rebuild();
    return { again: () => own.rebuild(), how: 'context().rebuild()', close: () => own.dispose() };
  },
  async rolldown() {
    const { rolldown } = await import('rolldown');
    const { output, ...input } = (await import('./rolldown.config.mjs')).default;
    const bundle = await rolldown(input);
    await bundle.write(output);
    return { again: () => bundle.write(output), how: 'write()를 다시 부름' };
  },
  async rollup() {
    const { rollup } = await import('rollup');
    const { output, ...input } = (await import('./rollup.config.mjs')).default;
    let cache;
    const once = async () => {
      const bundle = await rollup({ ...input, cache });
      ({ cache } = bundle);
      await bundle.write(output);
      await bundle.close();
    };
    await once();
    return { again: once, how: 'cache 옵션' };
  },
  async rspack() {
    const { rspack } = await import('@rspack/core');
    const { default: config } = await import('./rspack.config.mjs');
    return watching((done) =>
      rspack({ ...config, cache: true }).watch({ aggregateTimeout: 0 }, done),
    );
  },
  async webpack() {
    const { default: webpack } = await import('webpack');
    const { default: config } = await import('./webpack.config.mjs');
    const cache = { type: 'memory' };
    return watching((done) => webpack({ ...config, cache }).watch({ aggregateTimeout: 0 }, done));
  },
  async vite() {
    const { build } = await import('vite');
    const { default: config } = await import('./vite.config.mjs');
    const watcher = await build({
      ...config,
      configFile: false,
      build: { ...config.build, watch: {} },
    });
    const { done, fail, next } = builds();
    const first = next();
    watcher.on('event', (event) => {
      event.result?.close();
      if (event.code === 'END') done();
      if (event.code === 'ERROR') fail(event.error);
    });
    await first;
    return { next, watches: true, how: 'watch', close: () => watcher.close() };
  },
  async rsbuild() {
    const { createRsbuild } = await import('@rsbuild/core');
    const { default: config } = await import('./rsbuild.config.mjs');
    const { done, next } = builds();
    const own = await createRsbuild({ cwd: root, config });
    own.onAfterBuild(() => done());
    const first = next();
    const { close } = await own.build({ watch: true });
    await first;
    return { next, watches: true, how: 'watch', close };
  },
  async parcel() {
    const { Parcel } = await import('@parcel/core');
    const { done, fail, next } = builds();
    const own = new Parcel({
      entries: html ? [html] : Object.values(entries),
      defaultConfig: '@parcel/config-default',
      mode: 'production',
      shouldDisableCache: true,
      defaultTargetOptions: { shouldOptimize: true, sourceMaps: sourcemap, distDir: out },
    });
    const first = next();
    const { unsubscribe } = await own.watch((error, event) => {
      if (error || event.type === 'buildFailure') fail(error ?? event.diagnostics[0]);
      else done();
    });
    await first;
    return { next, watches: true, how: 'watch', close: unsubscribe };
  },
  async bun() {
    const once = async () => {
      const result = await Bun.build({
        entrypoints: html ? [html] : Object.values(entries),
        outdir: out,
        target: library ? 'node' : 'browser',
        splitting: true,
        minify: true,
        sourcemap: 'linked',
        define: { 'process.env.NODE_ENV': '"production"' },
      });
      if (!result.success) throw new Error(String(result.logs[0]));
    };
    await once();
    return { again: once, how: 'Bun.build()를 다시 부름' };
  },
  async zntc() {
    const { watch } = await import('@zntc/core');
    const { done, fail, next } = builds();
    const first = next();
    const handle = watch({
      entryPoints: Object.values(entries),
      outdir: out,
      bundle: true,
      format: 'esm',
      splitting: true,
      platform: library ? 'node' : 'browser',
      target: TARGET,
      jsx: 'automatic',
      minify: true,
      sourcemap,
      write: true,
      define: { 'process.env.NODE_ENV': '"production"' },
      watchDelay: 0,
      onReady: (event) => (event.errors?.length ? fail(new Error(event.errors[0].text)) : done()),
      onRebuild: (event) => (event.success === false ? fail(new Error(event.error)) : done()),
    });
    await first;
    return { next, watches: true, how: 'watch', close: () => handle.stop() };
  },
};

async function watching(start) {
  const { done, fail, next } = builds();
  const first = next();
  const watcher = start((error, stats) => {
    if (error || stats.hasErrors()) fail(error ?? new Error(stats.toString('errors-only')));
    else done();
  });
  await first;
  return {
    next,
    watches: true,
    how: 'watch',
    close: () => new Promise((end) => watcher.close(end)),
  };
}

/** The time from a change to the end of the build, or null when a watcher missed the first save. */
async function timed(bundler, value) {
  for (let attempt = 1; attempt <= 3; attempt++) {
    const built = bundler.watches && bundler.next();
    change(value);
    const started = performance.now();
    const build = built
      ? Promise.race([built, wait(60_000).then(() => 'missed')])
      : bundler.again();
    if ((await build) !== 'missed') return attempt === 1 ? performance.now() - started : null;
  }
  throw new Error('no build after three changes');
}

const contains = (text) =>
  fs
    .readdirSync(out, { recursive: true })
    .some(
      (file) => /\.m?js$/.test(file) && fs.readFileSync(join(out, file), 'utf8').includes(text),
    );

// Not every watcher keeps the process alive while it builds.
setInterval(() => {}, 1000);
try {
  const started = performance.now();
  let missed = 0;
  const bundler = await BUNDLERS[process.argv[2]]();
  const first = performance.now() - started;
  const again = [];
  // The first ones also warm up the bundler.
  for (let i = -2; i < edit.times; i++) {
    const value = `bench-${i + 2}-`;
    await wait(300);
    const ms = await timed(bundler, value);
    if (ms === null) missed++;
    else if (i >= 0) again.push(ms);
    if (!contains(value)) throw new Error('the output does not have the change');
  }
  fs.writeFileSync(edit.file, original);
  console.log(
    `@@${JSON.stringify({ first, again, missed: missed || undefined, how: bundler.how })}`,
  );
  await Promise.race([bundler.close?.(), wait(1000)]);
  process.exit(0);
} catch (error) {
  fs.writeFileSync(edit.file, original);
  console.error(error);
  process.exit(1);
}
