// Builds the entries of scripts/compare-packages.mjs with other bundlers, for --bundlers <folder>.
// Each one gets the options that mean the same as those for ZNTC and nothing that helps it.

import * as fs from 'node:fs';
import { createRequire } from 'node:module';
import { basename, join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

export const BUNDLERS = {
  esbuild: 'esbuild',
  rolldown: 'rolldown',
  rspack: '@rspack/core',
  bun: 'bun',
};

/** Which of them the folder has, and in which version. */
export function installedBundlers(folder) {
  const found = Object.entries(BUNDLERS).flatMap(([name, from]) => {
    const file = join(resolve(folder), 'node_modules', from, 'package.json');
    return fs.existsSync(file) ? [[name, JSON.parse(fs.readFileSync(file, 'utf8')).version]] : [];
  });
  if (found.length === 0)
    throw new Error(`none of ${Object.keys(BUNDLERS).join(', ')} is in ${folder}/node_modules`);
  return Object.fromEntries(found);
}

/** Bun only bundles in its own process. Its package has no program until its install script ran. */
export function programOf(name, folder) {
  if (name !== 'bun') return process.execPath;
  const cpu = process.arch === 'arm64' ? 'aarch64' : process.arch;
  const file = `node_modules/@oven/bun-${process.platform}-${cpu}/bin/bun`;
  return join(resolve(folder), file);
}

const NO_OPTION = 'there is no option for this target';

/** A clear refusal says that a feature is missing. That is something else than a wrong output. */
export const isRefusal = (message) =>
  [
    NO_OPTION,
    "Invalid target 'es5'",
    /to the configured target environment .* is not supported yet/,
    /top-level await.*(not (supported|available)|only)/i,
    /cannot be emitted in IIFE format|UNSUPPORTED/,
    // A package for Node in a build for the browser.
    /(Could not resolve "|Can't resolve ')(node:)?(child_process|crypto|events|fs|os|path|stream|tty|url|util|zlib)["']/,
  ].some((text) => (typeof text === 'string' ? message.includes(text) : text.test(message)));

/** Returns build(entry, outdir, mode), which writes the files or gives { build: message }. */
export async function openBundler(name, folder) {
  const from = createRequire(join(resolve(folder), 'package.json'));
  const load = () => import(pathToFileURL(from.resolve(BUNDLERS[name])).href);
  const build = await { esbuild, rolldown, rspack, bun }[name](load);
  return async (entry, outdir, mode, cwd) => {
    if (mode.platform === 'react-native') return { build: NO_OPTION };
    try {
      await build(entry, outdir, mode, cwd);
      return {};
    } catch (error) {
      const first = error?.errors?.[0] ?? error;
      const lines = String(first?.text ?? first?.message ?? first).split('\n');
      const text = lines.map((line) => line.trim()).filter(Boolean);
      return { build: text.slice(0, 2).join(' ').slice(0, 160) };
    }
  };
}

async function esbuild(load) {
  const { build } = await load();
  return (entry, outdir, mode, cwd) =>
    build({
      absWorkingDir: cwd,
      entryPoints: [entry],
      outdir,
      bundle: true,
      logLevel: 'silent',
      ...mode,
    });
}

async function rolldown(load) {
  const { rolldown: open } = await load();
  return async (entry, outdir, { platform, format, splitting, minify = false, target }, cwd) => {
    const transform = target ? { transform: { target } } : {};
    const bundle = await open({ input: entry, cwd, platform, logLevel: 'silent', ...transform });
    try {
      const single = splitting ? {} : { codeSplitting: false };
      await bundle.write({ dir: outdir, format, minify, ...single });
    } finally {
      await bundle.close();
    }
  };
}

async function rspack(load) {
  const { rspack: open } = await load();
  return (entry, outdir, { platform, format, splitting, minify, target }, cwd) => {
    const output = {
      esm: { module: true, chunkFormat: 'module', library: { type: 'module' }, iife: false },
      cjs: { library: { type: 'commonjs2' }, iife: false },
      iife: { iife: true },
    }[format];
    // Rspack only changes the syntax of files that go through a loader.
    const options = { jsc: { target } };
    const loader = { loader: 'builtin:swc-loader', options };
    const rules = [{ test: /\.[cm]?js$/, exclude: /core-js/, use: loader }];
    const compiler = open({
      context: cwd,
      mode: 'production',
      devtool: false,
      cache: false,
      entry: { [entryName(entry)]: entry },
      target: [platform === 'node' ? 'node' : 'web', ...(target ? [target] : [])],
      output: {
        path: outdir,
        filename: '[name].js',
        chunkFilename: '[name].js',
        asyncChunks: Boolean(splitting),
        ...output,
      },
      optimization: { minimize: Boolean(minify) },
      performance: { hints: false },
      ...(target ? { module: { rules } } : {}),
    });
    return new Promise((done, fail) => {
      compiler.run((error, stats) => {
        const first = error ?? stats.toJson({ all: false, errors: true }).errors[0];
        compiler.close(() => (first ? fail(first) : done()));
      });
    });
  };
}

async function bun() {
  return async (entry, outdir, { platform, format, splitting, minify, target }) => {
    if (target) throw new Error(NO_OPTION);
    const result = await globalThis.Bun.build({
      entrypoints: [entry],
      outdir,
      target: platform,
      format,
      splitting: Boolean(splitting),
      minify: Boolean(minify),
    });
    if (!result.success) throw result.logs[0];
  };
}

export const entryName = (entry) => basename(entry).replace(/\.\w+$/, '');
