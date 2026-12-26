// Compares bundlers for the web on real and public projects: production builds, builds after a change,
// development servers, memory and size. Everything that is built is run. Started by hand, see
// "웹 번들러 비교" in docs/TESTING.md.
//
//   node scripts/bench-web.mjs install --dir <dir> [--zntc <repository>] [--projects ...]
//   node scripts/bench-web.mjs measure --dir <dir> --out <dir> [--parts size,memory,build,rebuild,dev]
//     [--projects small,library,app-1000,app-10000,dashboard] [--bundlers zntc,esbuild,...]
//     [--runs 5] [--saves 10] [--max-load <cores / 4>] [--max-busy 0.15] [--force] [--keep] [--port 18191]
//   node scripts/bench-web.mjs report --out <dir>
//
// Only `install` downloads something. `measure` adds to the results that are there already, so it can
// run in parts.

import { execFile, spawn } from 'node:child_process';
import * as fs from 'node:fs';
import { loadavg } from 'node:os';
import { join, resolve } from 'node:path';
import { parseArgs } from 'node:util';
import { brotliCompressSync, gzipSync } from 'node:zlib';
import { BUILD, DEV, HAS_CACHE, WRITES_PAGE } from './bench-web/commands.mjs';
import { CONTENDERS, PROJECTS } from './bench-web/contenders.mjs';
import { install, projectRoot, versionsOf } from './bench-web/install.mjs';
import { checkBuild, closeBrowser, openDevPage } from './bench-web/pages.mjs';
import { writeReport } from './bench-web/report.mjs';
import { Busy, machine, median, quiet, refuseLoad } from './lib/bench-report.mjs';

const { values: options, positionals } = parseArgs({
  allowPositionals: true,
  options: {
    dir: { type: 'string' },
    out: { type: 'string' },
    zntc: { type: 'string', default: resolve(import.meta.dirname, '..') },
    projects: { type: 'string', default: Object.keys(PROJECTS).join(',') },
    bundlers: { type: 'string', default: Object.keys(CONTENDERS).join(',') },
    parts: { type: 'string', default: 'size,memory,build,rebuild,dev' },
    runs: { type: 'string', default: '5' },
    saves: { type: 'string', default: '10' },
    'max-load': { type: 'string' },
    'max-busy': { type: 'string', default: '0.15' },
    force: { type: 'boolean', default: false },
    keep: { type: 'boolean', default: false },
    port: { type: 'string', default: '18191' },
  },
});
const [command] = positionals;
const projects = options.projects.split(',');
const fail = (text, code = 2) => {
  console.error(text);
  process.exit(code);
};
for (const name of projects) if (!PROJECTS[name]) fail(`there is no project ${name}`);
if (command === 'install') {
  if (!options.dir) fail('needs --dir');
  install(resolve(options.dir), { zntc: options.zntc, projects });
  process.exit(0);
}
if (command === 'report') {
  if (!options.out) fail('needs --out');
  writeReport(resolve(options.out));
  process.exit(0);
}
if (command !== 'measure' || !options.dir || !options.out) fail('needs measure, --dir and --out');

const dir = resolve(options.dir);
const out = resolve(options.out);
const parts = options.parts.split(',');
const runs = Number(options.runs);
const saves = Number(options.saves);
const port = Number(options.port);
const wait = (ms) => new Promise((done) => setTimeout(done, ms));
/** These need a machine without other work. Sizes and memory do not depend on it. */
const TIMED = new Set(['build', 'rebuild', 'dev']);
const timed = parts.some((part) => TIMED.has(part));
if (timed && !options.force) {
  try {
    refuseLoad(options['max-load'] && Number(options['max-load']));
  } catch (error) {
    fail(`${error.message} Try again later, or use --force for a trial.`, 3);
  }
}
const rest = () => (options.force ? null : quiet(Number(options['max-busy'])));

// ---- Processes

const children = new Set();
function start(args, settings, cwd) {
  const temporary = `${settings.out}-tmp`;
  fs.mkdirSync(temporary, { recursive: true });
  const child = spawn(args[0], args.slice(1), {
    cwd,
    detached: true,
    stdio: ['ignore', 'pipe', 'pipe'],
    env: {
      ...process.env,
      BENCH: JSON.stringify(settings),
      NODE_ENV: settings.dev ? 'development' : 'production',
      TMPDIR: temporary,
      BROWSER: 'none',
      CI: '1',
      NO_COLOR: '1',
    },
  });
  children.add(child);
  child.text = '';
  for (const stream of [child.stdout, child.stderr])
    stream.on('data', (data) => (child.text = (child.text + data).slice(-20_000)));
  child.ended = new Promise((done) =>
    child.on('close', (code) => {
      children.delete(child);
      done(code);
    }),
  );
  return child;
}
const kill = (child, signal) => {
  try {
    process.kill(-child.pid, signal);
  } catch {}
};
async function stop(child) {
  kill(child, 'SIGTERM');
  await Promise.race([child.ended, wait(3000)]);
  kill(child, 'SIGKILL');
  await child.ended;
}
for (const signal of ['SIGINT', 'SIGTERM'])
  process.on(signal, () => {
    for (const child of children) kill(child, 'SIGKILL');
    restore();
    process.exit(1);
  });

const lastLines = (text) =>
  text
    .split('\n')
    .map((line) => line.trim())
    .filter(Boolean)
    .slice(0, 4)
    .join(' ')
    .replaceAll(dir, '')
    .slice(0, 400);

/** Runs a command to its end and returns how long that took. */
async function timeOf(args, settings, cwd, limit = 600_000) {
  const started = performance.now();
  const child = start(args, settings, cwd);
  const timer = setTimeout(() => kill(child, 'SIGKILL'), limit);
  const code = await child.ended;
  const ms = performance.now() - started;
  clearTimeout(timer);
  if (code !== 0) throw new Error(`the build failed (${code}): ${lastLines(child.text)}`);
  return ms;
}

const list = () =>
  new Promise((done) =>
    execFile('ps', ['-axo', 'pgid=,rss='], (_, text) =>
      done(text.split('\n').map((line) => line.trim().split(/\s+/).map(Number))),
    ),
  );
/** The resident memory of a process and all that it started, in bytes. */
const memoryOf = async (child) =>
  (await list()).reduce((sum, [group, rss]) => sum + (group === child.pid ? rss * 1024 : 0), 0);

// ---- Files that change during a measurement

const changed = new Map();
function change(root, [path, from, to], value) {
  const file = join(root, path);
  if (!changed.has(file)) changed.set(file, fs.readFileSync(file, 'utf8'));
  const text = changed.get(file);
  if (!text.includes(from)) throw new Error(`${path} has no ${from}`);
  const next = to.replace('$', value);
  fs.writeFileSync(file, from ? text.replace(from, () => next) : next + text);
}
function restore() {
  for (const [file, text] of changed) fs.writeFileSync(file, text);
  changed.clear();
}

// ---- One bundler, one project

function settingsOf(name, bundler, more) {
  const project = PROJECTS[name];
  const root = projectRoot(dir, name);
  const files = project.entries ?? [project.entry];
  const nameOf = (file) => (project.library ? file.match(/([^/]+)\.\w+$/)[1] : 'main');
  const html = project.library ? null : join(root, 'index.html');
  const page = html && fs.readFileSync(html, 'utf8');
  const script = /\s*<script type="module".*<\/script>/;
  const target = join(dir, 'work', name, bundler);
  const pageFile = `${target}-page.html`;
  if (page) {
    fs.mkdirSync(join(dir, 'work', name), { recursive: true });
    fs.writeFileSync(pageFile, page.replace(script, ''));
  }
  return {
    root,
    entries: Object.fromEntries(files.map((file) => [nameOf(file), join(root, file)])),
    html,
    page: page?.replace(script, ''),
    devPage: page?.replace(
      script,
      `<link rel="stylesheet" href="/main.css"><script type="module" src="/main.js"></script>
    <script>new EventSource('/esbuild').addEventListener('change', () => location.reload());</script>`,
    ),
    library: !!project.library,
    worker: project.worker ? join(root, project.worker) : null,
    pageFile,
    out: target,
    cache: null,
    minify: true,
    sourcemap: true,
    dev: false,
    port,
    ...more,
  };
}

const filesOf = (folder) =>
  fs
    .readdirSync(folder, { recursive: true, withFileTypes: true })
    .filter((entry) => entry.isFile())
    .map((entry) => join(entry.parentPath, entry.name));

async function build(name, bundler, more) {
  const settings = settingsOf(name, bundler, more);
  fs.rmSync(settings.out, { recursive: true, force: true });
  const ms = await timeOf(BUILD[bundler](dir, settings), settings, settings.root);
  if (settings.html && !WRITES_PAGE.has(bundler)) writePage(settings);
  return { ms, settings };
}
/** The page that a user of a bundler without pages writes once by hand: the entry and all styles. */
function writePage({ page, out: folder }) {
  const relative = filesOf(folder).map((file) => file.slice(folder.length + 1));
  const entry = relative.find((file) => file === 'main.js' || file === 'index.js');
  const styles = relative
    .filter((file) => file.endsWith('.css'))
    .map((file) => `<link rel="stylesheet" href="./${file}">`);
  const script = `<script type="module" src="./${entry}"></script>`;
  const text = page
    .replace('</head>', `${styles.join('')}</head>`)
    .replace('</body>', `${script}</body>`);
  fs.writeFileSync(join(folder, 'index.html'), text);
}

/** What is wrong with the output, or null. */
async function check(name, settings) {
  const project = PROJECTS[name];
  if (!project.library) return { wrong: await checkBuild(dir, settings.out, project.pages) };
  const script = join(settings.root, project.check);
  return new Promise((done) =>
    execFile(process.execPath, [script, settings.out], (error, text, problem) => {
      const reason = /^\w*Error[^\n]*/m.exec(problem)?.[0] ?? lastLines(problem);
      done(
        error ? { wrong: reason } : { wrong: null, copies: text.includes('copies') || undefined },
      );
    }),
  );
}

const PARTS = {
  /** Size and correctness, with and without minify. */
  async size(name, bundler) {
    const samples = [];
    for (const minify of [true, false]) {
      const { settings } = await build(name, bundler, { minify });
      const { wrong, copies } = await check(name, settings);
      const sample = { minify, works: !wrong, wrong: wrong ?? undefined, copies, files: 0, map: 0 };
      for (const type of ['js', 'css']) sample[type] = { raw: 0, gzip: 0, brotli: 0 };
      for (const file of filesOf(settings.out)) {
        if (file.endsWith('.map')) {
          sample.map += fs.statSync(file).size;
          continue;
        }
        sample.files++;
        const type = file.match(/\.m?(js|css)$/)?.[1];
        if (!type) continue;
        const code = fs.readFileSync(file);
        sample[type].raw += code.length;
        sample[type].gzip += gzipSync(code, { level: 9 }).length;
        sample[type].brotli += brotliCompressSync(code).length;
      }
      samples.push(sample);
    }
    return samples;
  },

  /** The highest memory of all processes together. A short build can have its peak between two
   *  looks, so the highest of the largest single process counts, too. */
  async memory(name, bundler) {
    const settings = settingsOf(name, bundler);
    fs.rmSync(settings.out, { recursive: true, force: true });
    const args = BUILD[bundler](dir, settings);
    const child = start(['/usr/bin/time', '-l', ...args], settings, settings.root);
    let peak = 0;
    let running = true;
    child.ended.then(() => (running = false));
    while (running) {
      peak = Math.max(peak, await memoryOf(child));
      await wait(10);
    }
    if ((await child.ended) !== 0) throw new Error(`the build failed: ${lastLines(child.text)}`);
    const single = Number(/(\d+)\s+maximum resident set size/.exec(child.text)?.[1] ?? 0);
    return [{ peak: Math.max(peak, single) }];
  },

  /** Production builds: nothing cached, and everything cached that the bundler can cache. */
  async build(name, bundler, round) {
    const samples = [];
    for (const minify of [true, false]) {
      const busy = await rest();
      const { ms, settings } = await build(name, bundler, { minify });
      if (round === 0) {
        const { wrong } = await check(name, settings);
        if (wrong) throw new Error(`the output does not work: ${wrong}`);
      }
      samples.push({ minify, cache: 'none', ms, busy });
    }
    if (!HAS_CACHE.has(bundler)) return samples;
    const cache = join(dir, 'work', name, `${bundler}-cache`);
    fs.rmSync(cache, { recursive: true, force: true });
    await build(name, bundler, { cache });
    await wait(500);
    const busy = await rest();
    const { ms, settings } = await build(name, bundler, { cache });
    if (round === 0) {
      const { wrong } = await check(name, settings);
      if (wrong) throw new Error(`the output from the cache does not work: ${wrong}`);
    }
    samples.push({ minify: true, cache: 'full', ms, busy });
    fs.rmSync(cache, { recursive: true, force: true });
    return samples;
  },

  /** Builds in one process, each after a change of one file. */
  async rebuild(name, bundler) {
    const settings = settingsOf(name, bundler);
    const script = join(dir, 'configs/rebuild.mjs');
    if (!fs.readFileSync(script, 'utf8').includes(`\n  async ${bundler}(`)) return [];
    fs.rmSync(settings.out, { recursive: true, force: true });
    const [program] = bundler === 'bun' ? BUILD.bun(dir, settings) : [process.execPath];
    const [path, from, to] = PROJECTS[name].edits.component;
    const edit = { file: join(settings.root, path), from, to, times: saves };
    const busy = await rest();
    // The script puts the file back itself, unless it is killed.
    changed.set(edit.file, fs.readFileSync(edit.file, 'utf8'));
    const child = start([program, script, bundler], { ...settings, edit }, settings.root);
    let result;
    child.stdout.on('data', (data) => {
      const line = /@@(\{.*\})/.exec(data);
      if (line) result = JSON.parse(line[1]);
    });
    const code = await child.ended;
    restore();
    if (code !== 0 || !result) throw new Error(`no rebuild (${code}): ${lastLines(child.text)}`);
    return [{ ...result, busy }];
  },

  /** The development server: until the page is there, and from a save until the page shows it. */
  async dev(name, bundler) {
    const project = PROJECTS[name];
    if (!DEV[bundler] || project.library) return [];
    const cache = join(dir, 'work', name, `${bundler}-dev-cache`);
    fs.rmSync(cache, { recursive: true, force: true });
    const samples = [];
    for (const kept of ['none', 'full']) {
      const settings = settingsOf(name, bundler, { dev: true, minify: false, cache });
      // Whoever starts a server again has its files still, and Parcel does not write them again.
      if (kept === 'none') fs.rmSync(settings.out, { recursive: true, force: true });
      const busy = await rest();
      const view = await openDevPage(dir, project.pages[0].ready);
      const started = performance.timeOrigin + performance.now();
      const child = start(DEV[bundler](dir, settings), settings, settings.root);
      try {
        const url = `http://localhost:${port}/`;
        for (;;) {
          const answer = await fetch(url, { headers: { accept: 'text/html' } }).catch(() => null);
          await answer?.body?.cancel();
          if (answer?.ok) break;
          if (
            child.exitCode !== null ||
            performance.timeOrigin + performance.now() > started + 180_000
          )
            throw new Error(`the server does not answer: ${lastLines(child.text)}`);
          await wait(5);
        }
        await view.page.goto(url, { waitUntil: 'commit' });
        const sample = { cache: kept, busy };
        sample.start = (await view.next('ready', 'yes', 180_000)) - started;
        samples.push(sample);
        if (kept === 'none') {
          await wait(1500);
          continue;
        }
        sample.memory = await memoryOf(child);
        const ahead = await view.ahead();
        // The first ones also warm up the bundler.
        sample.kept = {};
        for (const what of ['component', 'css']) {
          await view.page.evaluate(() => (globalThis.__benchKept = true));
          sample[what] = [];
          for (let i = -2; i < saves; i++) {
            const value = String(1000 + i + (what === 'css' ? 500 : 0));
            // A watcher can miss a save. Whoever works there saves again, and that time does not count.
            for (let attempt = 1; ; attempt++) {
              await wait(400);
              const saved = performance.timeOrigin + performance.now();
              change(settings.root, project.edits[what], value);
              try {
                const ms = (await view.next(what, value, 10_000)) - ahead - saved;
                if (i >= 0 && attempt === 1) sample[what].push(ms);
                break;
              } catch (error) {
                if (attempt === 3) throw error;
                sample.missed = (sample.missed ?? 0) + 1;
              }
            }
          }
          sample.kept[what] = await view.page.evaluate(() => globalThis.__benchKept === true);
        }
        sample.memoryAfter = await memoryOf(child);
        sample.errors = view.errors.length ? view.errors.slice(0, 3) : undefined;
      } finally {
        await stop(child);
        await view.close();
        restore();
      }
    }
    fs.rmSync(cache, { recursive: true, force: true });
    return samples;
  },
};

// ---- The runs

fs.mkdirSync(out, { recursive: true });
const path = join(out, 'results.json');
const report = fs.existsSync(path)
  ? JSON.parse(fs.readFileSync(path, 'utf8'))
  : { kind: 'web', date: '', machine: machine(), settings: {}, sessions: [], apps: [] };
report.sessions.push({
  date: new Date().toISOString(),
  loadAtStart: Number(loadavg()[0].toFixed(1)),
  forced: options.force && timed,
  settings: { parts, runs, saves },
});
report.settings = { runs, saves, loadAtStart: report.sessions.at(-1).loadAtStart };

function save() {
  report.date = new Date().toISOString();
  fs.writeFileSync(path, `${JSON.stringify(report, null, 2)}\n`);
  writeReport(out);
}

function entryOf(name, bundler) {
  let app = report.apps.find((each) => each.name === name);
  if (!app) report.apps.push((app = { name, title: PROJECTS[name].title, bundlers: {} }));
  const versions = versionsOf(dir, bundler);
  const known = app.bundlers[bundler];
  // Values of another version say nothing about this one.
  if (!known || JSON.stringify(known.versions) !== JSON.stringify(versions))
    app.bundlers[bundler] = { versions, samples: [], problems: {} };
  return app.bundlers[bundler];
}

let code = 0;
const failed = new Set();
try {
  for (const name of projects) {
    if (!fs.existsSync(projectRoot(dir, name))) fail(`${name} is not installed`);
    for (const part of parts) {
      const turn = options.bundlers
        .split(',')
        .filter((each) => versionsOf(dir, each) && !PROJECTS[name].without?.includes(each));
      for (const bundler of turn) {
        const entry = entryOf(name, bundler);
        delete entry.problems[part];
        // A trial and a real measurement do not mix, and a size replaces the one from before.
        entry.samples = entry.samples.filter(
          (sample) => sample.part !== part || (TIMED.has(part) && !sample.forced && !options.force),
        );
      }
      // Round 0 fills the file cache of the system and does not count.
      const [first, last] = TIMED.has(part) ? [0, runs] : [1, part === 'memory' ? 3 : 1];
      for (let round = first; round <= last; round++) {
        for (const bundler of round % 2 ? turn : [...turn].reverse()) {
          const entry = entryOf(name, bundler);
          if (entry.problems[part]) continue;
          try {
            const samples = await PARTS[part](name, bundler, round);
            const forced = options.force && TIMED.has(part) ? true : undefined;
            if (round > 0)
              entry.samples.push(...samples.map((sample) => ({ part, ...sample, forced })));
            const told = samples.map((sample) =>
              JSON.stringify(sample, (_, value) =>
                Array.isArray(value) && typeof value[0] === 'number' ? median(value) : value,
              ),
            );
            console.log(`${name} ${part} ${round || 'warm-up'} ${bundler}: ${told.join(' ')}`);
          } catch (error) {
            if (error instanceof Busy) throw error;
            const problem = String(error.message ?? error).split('\n')[0];
            console.log(`${name} ${part} ${bundler}: ${problem}`);
            // Once may be chance. What fails twice does not work.
            const key = `${name} ${part} ${bundler}`;
            if (failed.has(key)) entry.problems[part] = problem;
            failed.add(key);
          }
          // Up to 100 MB each. --keep is for looking at them.
          if (!options.keep) fs.rmSync(join(dir, 'work', name), { recursive: true, force: true });
          save();
        }
      }
    }
  }
} catch (error) {
  code = error instanceof Busy ? 3 : 1;
  console.error(error instanceof Busy ? `${error.message} Stopped, the results are kept.` : error);
} finally {
  restore();
  await closeBrowser();
}
process.exit(code);
