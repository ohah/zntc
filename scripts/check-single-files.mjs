#!/usr/bin/env node
// Converts every file of real ES module packages to CommonJS on its own, as test runners do, loads the
// result with require() and compares what it exports with Node itself. See "파일 하나씩 변환" in
// docs/TESTING.md.
//
//   node scripts/check-single-files.mjs [--only d3,date-fns] [--forms plain,minify,es5,es2017]
//     [--jobs 3] [--core packages/core] [--addon <file>]
//     [--packages <folder with package.json and node_modules>]
//
// The packages are those of compare-packages:
//
//   bun install --frozen-lockfile --ignore-scripts --cwd scripts/compare-packages
//
// Exits with 1 when a package exports something else than in Node, or cannot be converted or loaded.

import { spawn, spawnSync } from 'node:child_process';
import * as fs from 'node:fs';
import { dirname, join, relative, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { parseArgs } from 'node:util';

const root = resolve(import.meta.dirname, '..');
const { values: options } = parseArgs({
  options: {
    only: { type: 'string' },
    forms: { type: 'string', default: 'plain,minify,es5,es2017' },
    jobs: { type: 'string', default: '3' },
    core: { type: 'string', default: join(root, 'packages/core') },
    addon: { type: 'string' },
    packages: { type: 'string', default: join(import.meta.dirname, 'compare-packages') },
    // One package in a process of its own, because a crash of the compiler ends it.
    worker: { type: 'string' },
  },
});
const FORMS = {
  plain: {},
  minify: { minify: true },
  es5: { target: 'es5' },
  es2017: { target: 'es2017' },
};
/** Packages that say nothing about the conversion. */
const SKIPPED = {
  '@angular/core': 'needs a compiler of its own',
  'fast-xml-parser': 'needs a package that only exists for import',
  '@noble/hashes': 'its main file only throws an error',
  zx: 'loads CommonJS files next to its own by their name',
};

const installed = join(options.packages, 'node_modules');
const readJson = (path) => JSON.parse(fs.readFileSync(path, 'utf8'));
/** The names and the kinds of their values. */
const SHOW = `const show = (all) => console.log(JSON.stringify(Object.keys(all)
  .filter((name) => name !== '__esModule' && name !== 'module.exports').sort()
  .map((name) => name + ': ' + typeof all[name]))); setTimeout(process.exit, 100);`;

function load(cwd, flags, code) {
  const run = spawnSync(process.execPath, [...flags, '-e', SHOW + code], {
    cwd,
    encoding: 'utf8',
    timeout: 60_000,
  });
  const names = run.stdout.split('\n').find((line) => line.startsWith('['));
  if (names) return { names: JSON.parse(names) };
  const error = run.stderr.split('\n').find((line) => /Error/.test(line));
  return { error: (error ?? `exit code ${run.status}`).trim().slice(0, 200) };
}

/** Lets require() find the files that import would take. */
function takeImports(target) {
  if (!target || typeof target !== 'object') return;
  const file = target.import ?? target.module ?? target.default;
  if (file && (target.require || target.import)) target.require = file;
  delete target['module-sync'];
  for (const value of Object.values(target)) takeImports(value);
}

/** A copy of the package with every ES module converted. Returns the first file that cannot be. */
function convert(core, from, to, form) {
  let problem;
  const visit = (folder) => {
    for (const entry of fs.readdirSync(folder, { withFileTypes: true })) {
      const path = join(folder, entry.name);
      const copy = join(to, relative(from, path));
      if (entry.isDirectory()) {
        if (entry.name !== 'node_modules') visit(path);
        continue;
      }
      if (!/\.(?:m?js|json)$/.test(entry.name)) continue;
      fs.mkdirSync(dirname(copy), { recursive: true });
      if (entry.name === 'package.json') {
        const manifest = { ...readJson(path), type: 'commonjs' };
        takeImports(manifest.exports);
        takeImports(manifest.imports);
        if (!manifest.exports && manifest.module) manifest.main = manifest.module;
        // Node would read .mjs as an ES module.
        fs.writeFileSync(copy, JSON.stringify(manifest).replaceAll('.mjs"', '.mjs.js"'));
        continue;
      }
      const code = fs.readFileSync(path, 'utf8');
      const isModule =
        entry.name.endsWith('.mjs') || /(?:^|[;}\n])\s*(?:import|export)\b/.test(code);
      if (entry.name.endsWith('.json') || !isModule) {
        fs.copyFileSync(path, copy);
        continue;
      }
      const source = code.replace(
        /(\b(?:from|import)\s*\(?\s*["'][^"'\n]*\.mjs)(["'])/g,
        '$1.js$2',
      );
      let output = 'throw new Error("not converted")';
      try {
        const filename = path.replace(/\.mjs$/, '.js');
        const settings = { filename, format: 'cjs', platform: 'node', ...FORMS[form] };
        output = core.transpile(source, settings).code;
      } catch (error) {
        problem ??= `${relative(from, path)}: ${String(error.message).split('\n')[0]}`;
      }
      fs.writeFileSync(entry.name.endsWith('.mjs') ? `${copy}.js` : copy, output);
    }
  };
  visit(from);
  return problem;
}

async function work(name) {
  const core = await import(pathToFileURL(join(options.core, 'dist/index.js')).href);
  core.init(options.addon);
  const specifier = JSON.stringify(name);
  const native = load(
    options.packages,
    ['--input-type=module'],
    `show(await import(${specifier}))`,
  );
  // Below node_modules the copy finds the other packages, and git does not see it.
  const place = join(installed, '.single-files', String(process.pid));
  let failed = false;
  try {
    for (const form of options.forms.split(',')) {
      fs.rmSync(place, { recursive: true, force: true });
      const copy = join(place, 'node_modules', name);
      const problem = convert(core, join(installed, name), copy, form);
      const loaded = load(place, [], `show(require(${specifier}))`);
      let fault = native.error ? `Node itself: ${native.error}` : loaded.error;
      if (!fault) {
        const missing = native.names.filter((one) => !loaded.names.includes(one));
        const other = loaded.names.filter((one) => !native.names.includes(one));
        if (missing.length + other.length > 0)
          fault = `missing ${missing.slice(0, 5).join(', ') || 'nothing'}, instead ${other.slice(0, 5).join(', ') || 'nothing'}`;
      }
      // A file that nothing loads here still has to convert.
      const faults = [problem, fault].filter(Boolean);
      if (faults.length === 0) continue;
      failed = true;
      console.log(`FAIL ${name} ${form}: ${faults.join('; ')}`);
    }
  } finally {
    fs.rmSync(place, { recursive: true, force: true });
  }
  core.close();
  process.exit(failed ? 1 : 0);
}

if (options.worker) await work(options.worker);

const only = options.only?.split(',');
const names = Object.keys(readJson(join(options.packages, 'package.json')).dependencies).filter(
  (name) => {
    if (only) return only.includes(name);
    const manifest = readJson(join(installed, name, 'package.json'));
    // Two versions of a package share the name that their files import each other by.
    return manifest.type === 'module' && manifest.name === name && !SKIPPED[name];
  },
);
if (names.length === 0) {
  console.error('No package to check: --only takes names of its package.json');
  process.exit(1);
}
let failures = 0;
const queue = [...names];
await Promise.all(
  Array.from({ length: Number(options.jobs) }, async () => {
    for (let name; (name = queue.shift()); ) {
      const args = [import.meta.filename, ...process.argv.slice(2), '--worker', name];
      const child = spawn(process.execPath, args, { stdio: ['ignore', 'inherit', 'pipe'] });
      let stderr = '';
      child.stderr.on('data', (data) => (stderr += data));
      const code = await new Promise((exit) => child.on('close', exit));
      if (code !== 0) failures++;
      if (code !== 0 && code !== 1) {
        const reason = stderr.match(/panic: ([^\n]*)/)?.[1] ?? `exit code ${code}`;
        console.log(`FAIL ${name}: the compiler crashed: ${reason}`);
      }
    }
  }),
);
console.log(`${names.length - failures} of ${names.length} packages export the same as in Node`);
process.exit(failures > 0 ? 1 : 0);
