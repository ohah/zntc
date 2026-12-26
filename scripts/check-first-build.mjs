// Compares the first build with the one of the published version: time and highest memory, and
// the time of transpile(). Fails when one of them is worse than the limit. See "첫 빌드 비교" in
// docs/TESTING.md.
//
//   node scripts/check-first-build.mjs [--app <React Native app> ...] [--runs 5] [--limit 1.1]
//     [--against latest | <version> | <folder with node_modules/@zntc>] [--addon <zntc.node>]
//
// Each build has a process of its own, and the versions take turns.

import { execFile, execFileSync } from 'node:child_process';
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from 'node:fs';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { basename, dirname, join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { parseArgs, promisify } from 'node:util';

const self = fileURLToPath(import.meta.url);
const repo = dirname(dirname(self));

if (process.argv[2] === '--measure') {
  console.log(JSON.stringify(await measure(JSON.parse(process.argv[3]))));
  process.exit(0);
}

/** One first build in this process, or transpile() of one file. */
async function measure({ packages, addon, reactNative, dev, app, entry, transpile, splitting }) {
  process.chdir(app);
  const load = (name) => import(pathToFileURL(join(packages, name, 'dist/index.js')));
  const core = await load('core');
  core.init(addon);
  if (transpile) {
    const code = readFileSync(transpile, 'utf8');
    // The first calls are slower and say more about the process than about the file.
    const times = Array.from({ length: 9 }, () => {
      const start = performance.now();
      core.transpile(code, { filename: basename(transpile) });
      return performance.now() - start;
    });
    return { ms: median(times.slice(2)) };
  }
  const preset = reactNative ? await load('react-native') : null;
  const start = performance.now();
  const result = preset
    ? await preset.bundleRn({
        entry,
        projectRoot: app,
        rnPlatform: 'ios',
        dev,
        sourcemap: true,
        outfile: join(app, 'unused.js'),
        override: { logLevel: 'silent' },
      })
    : await core.build({
        entryPoints: [join(app, entry)],
        platform: 'browser',
        format: 'esm',
        write: false,
        ...(splitting && { splitting, outdir: join(app, 'unused') }),
        logLevel: 'silent',
        jsx: 'automatic',
        devMode: dev,
        minify: !dev,
        define: { 'process.env.NODE_ENV': JSON.stringify(dev ? 'development' : 'production') },
      });
  const ms = performance.now() - start;
  if (result.errors?.length) throw new Error(result.errors[0].text ?? String(result.errors[0]));
  return { ms, mb: process.resourceUsage().maxRSS / 1024 };
}

function median(list) {
  return list.toSorted((a, b) => a - b)[Math.floor(list.length / 2)];
}

const { values: options } = parseArgs({
  options: {
    app: { type: 'string', multiple: true },
    runs: { type: 'string', default: '5' },
    limit: { type: 'string', default: '1.1' },
    against: { type: 'string', default: 'latest' },
    addon: { type: 'string' },
  },
});
const runs = Number(options.runs);
const limit = Number(options.limit);
const work = mkdtempSync(join(tmpdir(), 'zntc-first-build-'));
process.on('exit', () => rmSync(work, { recursive: true, force: true }));

function published() {
  if (existsSync(join(options.against, 'node_modules/@zntc'))) return resolve(options.against);
  const dir = join(work, 'published');
  mkdirSync(dir);
  writeFileSync(join(dir, 'package.json'), '{ "private": true }');
  const names = ['core', 'react-native'].map((name) => `@zntc/${name}@${options.against}`);
  const flags = ['--no-audit', '--no-fund', '--legacy-peer-deps', '--silent'];
  execFileSync('npm', ['install', ...flags, ...names], { cwd: dir, stdio: 'inherit' });
  return dir;
}

const from = createRequire(join(repo, 'examples/react-19-zntc/package.json'));
const reactDir = dirname(from.resolve('react/package.json'));
const domDir = dirname(from.resolve('react-dom/package.json'));

/** React with its DOM, as the smallest app that is not a toy: one big file of CommonJS. */
function webApp() {
  const dir = join(work, 'web');
  mkdirSync(join(dir, 'node_modules'), { recursive: true });
  const link = (name, target) => symlinkSync(target, join(dir, 'node_modules', name), 'junction');
  link('react', reactDir);
  link('react-dom', domDir);
  writeFileSync(
    join(dir, 'main.jsx'),
    `import { useState } from 'react';
import { createRoot } from 'react-dom/client';
function App() {
  const [count, setCount] = useState(0);
  return <button onClick={() => setCount(count + 1)}>{count}</button>;
}
createRoot(document.getElementById('root')).render(<App />);
`,
  );
  return dir;
}

/**
 * An app whose pages are opened with `import()`. Each page has files of its own, reads some of the
 * files that all pages share, and passes on the namespace of one file.
 */
function appOfPages(pages) {
  const dir = join(work, `pages-${pages}`);
  const own = 10;
  const shared = pages * 2;
  const write = (file, code) => writeFileSync(join(dir, file), code);
  const functions = (name) =>
    Array.from(
      { length: 6 },
      (_, i) =>
        `export function ${name}_${i}(input) { const list = [${i}, input]; for (const item of list) total += String(item).length; return total; }`,
    ).join('\n');
  mkdirSync(join(dir, 'shared'), { recursive: true });
  for (let i = 0; i < shared; i++) {
    write(`shared/s${i}.js`, `let total = 0;\n${functions(`s${i}`)}`);
  }
  const all = Array.from({ length: shared }, (_, i) => `export * from './s${i}.js';`);
  write('shared/index.js', all.join('\n'));
  for (let page = 0; page < pages; page++) {
    mkdirSync(join(dir, `page${page}`));
    for (let i = 0; i < own; i++) {
      const read = [(page * 7 + i) % shared, (page + i * 13 + 1) % shared];
      const next = i + 1 < own ? `import * as next from './c${i + 1}.js';` : 'const next = {};';
      write(
        `page${page}/c${i}.js`,
        `import { s${read[0]}_1 as one, s${read[1]}_2 as two } from '../shared/index.js';
${next}
let total = 0;
${functions(`c${i}`)}
export default () => [one(total), two(1), next];`,
      );
    }
    write(`page${page}/index.js`, "import show from './c0.js'; export default () => show();");
  }
  const calls = Array.from(
    { length: pages },
    (_, page) => `() => import('./page${page}/index.js'),`,
  );
  write('main.js', `for (const open of [${calls.join('\n')}]) open().then((m) => m.default());`);
  return dir;
}

const bare = join(repo, 'examples/react-native-bare');
const apps = options.app ?? (existsSync(join(bare, 'node_modules/react-native')) ? [bare] : []);
if (!apps.length)
  console.log('No React Native app: install examples/react-native-bare or use --app.');
const inputs = [
  { name: 'web', app: webApp(), entry: 'main.jsx', reactNative: false },
  // Four times the chunks and files. The time may grow with them, but not with their square.
  ...[25, 100].map((pages) => ({
    name: `${pages} pages`,
    app: appOfPages(pages),
    entry: 'main.js',
    reactNative: false,
    splitting: true,
  })),
  ...apps.map((app) => ({
    name: basename(app),
    app: resolve(app),
    entry: 'index.js',
    reactNative: true,
  })),
  // Of three sizes, so that a step that is quadratic in the size of a file stands out.
  ...[
    join(reactDir, 'cjs/react.production.js'),
    join(domDir, 'cjs/react-dom-server.browser.production.js'),
    join(domDir, 'cjs/react-dom-client.development.js'),
  ].map((file) => ({
    name: `transpile ${Math.round(statSync(file).size / 1000)} KB`,
    app: work,
    transpile: file,
  })),
];

const old = join(published(), 'node_modules/@zntc');
const versions = [
  { packages: old, addon: undefined },
  { packages: join(repo, 'packages'), addon: options.addon && resolve(options.addon) },
];
const run = promisify(execFile);
async function build(version, input) {
  const { stdout } = await run(process.execPath, [
    self,
    '--measure',
    JSON.stringify({ ...version, ...input }),
  ]);
  return JSON.parse(stdout.trim().split('\n').at(-1));
}

let failed = false;
console.log(`published: ${old}\n`);
for (const input of inputs) {
  for (const dev of input.transpile ? [undefined] : input.splitting ? [false] : [false, true]) {
    const results = versions.map(() => []);
    // The first round fills the caches of the system and does not count.
    for (let i = 0; i <= runs; i++) {
      for (const v of i % 2 ? [1, 0] : [0, 1]) {
        const one = await build(versions[v], { ...input, dev });
        if (i) results[v].push(one);
      }
    }
    for (const [key, unit] of input.transpile
      ? [['ms', 'ms']]
      : [
          ['ms', 'ms'],
          ['mb', 'MB'],
        ]) {
      const [before, now] = results.map((list) => median(list.map((one) => one[key])));
      const over = now > before * limit;
      failed ||= over;
      const name = input.transpile ? input.name : `${input.name} ${dev ? 'dev' : 'prod'}`;
      const digits = input.transpile ? 1 : 0;
      const change = `${before.toFixed(digits)} -> ${now.toFixed(digits)} ${unit}`;
      console.log(
        `${name.padEnd(28)} ${change.padEnd(20)} x${(now / before).toFixed(2)}${over ? '  OVER' : ''}`,
      );
    }
  }
}
if (failed)
  console.log(
    `\nWorse than the published version by more than ${Math.round((limit - 1) * 100)} %.`,
  );
process.exit(failed ? 1 : 0);
