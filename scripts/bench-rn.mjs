// Compares bundlers on React Native apps that have them installed: start of the dev server,
// time from a save to the update, release bundle, memory. Started by hand, see
// "React Native 번들러 비교" in docs/TESTING.md.
//
//   node scripts/bench-rn.mjs --app [name=]<dir> [--app ...] --out <dir>
//     [--bundlers zntc,metro,repack] [--runs 5] [--saves 20] [--platform ios]
//     [--entry index.js] [--edit App.tsx] [--max-load <cores / 4>] [--max-busy 0.15]
//     [--port 18091]

import { execFile, spawn } from 'node:child_process';
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  statSync,
  writeFileSync,
} from 'node:fs';
import { cpus, loadavg, tmpdir } from 'node:os';
import { basename, dirname, join, resolve } from 'node:path';
import { parseArgs } from 'node:util';

import { Busy, machine, median, quiet, refuseLoad, table } from './lib/bench-report.mjs';

const { values: options } = parseArgs({
  options: {
    app: { type: 'string', multiple: true },
    out: { type: 'string' },
    bundlers: { type: 'string', default: 'zntc,metro,repack' },
    runs: { type: 'string', default: '5' },
    saves: { type: 'string', default: '20' },
    platform: { type: 'string', default: 'ios' },
    entry: { type: 'string', default: 'index.js' },
    edit: { type: 'string', default: 'App.tsx' },
    'max-load': { type: 'string', default: String(cpus().length / 4) },
    'max-busy': { type: 'string', default: '0.15' },
    port: { type: 'string', default: '18091' },
  },
});
if (!options.app?.length || !options.out) {
  console.error('needs --app and --out');
  process.exit(2);
}
const { platform, entry } = options;
const runs = Number(options.runs);
const saves = Number(options.saves);
/** The share of all cores that other work may use when a measurement starts. */
const maxBusy = Number(options['max-busy']);
const origin = `localhost:${options.port}`;
const out = resolve(options.out);
const wait = (ms) => new Promise((done) => setTimeout(done, ms));

// Other work on the machine would be measured, too.
try {
  refuseLoad(Number(options['max-load']));
} catch (error) {
  console.error(`${error.message} Try again later.`);
  process.exit(3);
}

// ---- The bundlers

/** The URL that the app asks for, less what only names the app. */
const query = `platform=${platform}&dev=true&lazy=true&minify=false&modulesOnly=false&runModule=true`;
const bundleUrl = `http://${origin}/index.bundle?${query}`;

const BUNDLERS = {
  zntc: {
    commands: '@zntc/react-native/commands',
    versions: ['@zntc/react-native', '@zntc/core'],
    socket: '/hot',
    hello: { type: 'hmr:connected', bundleEntry: entry, platform },
    isUpdate: (message) => message.type === 'hmr:update' && message.modules?.length > 0,
    isError: (message) => message.type === 'hmr:error',
  },
  metro: {
    versions: ['metro'],
    socket: '/hot',
    hello: { type: 'register-entrypoints', entryPoints: [bundleUrl] },
    isUpdate: (message) => message.type === 'update' && message.body.modified.length > 0,
    isError: (message) => message.type === 'error',
  },
  repack: {
    commands: '@callstack/repack/commands/rspack',
    versions: ['@callstack/repack', '@rspack/core'],
    startArgs: ['--platform', platform, '--no-reverse-port'],
    socket: `/__hmr?platform=${platform}`,
    // Only says that there is something. The app then asks for the code.
    announces: true,
    isUpdate: (message) => message.action === 'ok',
    isError: () => false,
  },
};

/** The folder of a package, looked up from the real place of `from` as Node does it. */
function packageDir(from, name) {
  for (let dir = realpathSync(from); dir !== dirname(dir); dir = dirname(dir)) {
    const path = join(dir, 'node_modules', name);
    if (existsSync(join(path, 'package.json'))) return path;
  }
  return null;
}
const versionOf = (dir) => JSON.parse(readFileSync(join(dir, 'package.json'), 'utf8')).version;
function versionsOf(app, bundler) {
  const found = {};
  for (const name of BUNDLERS[bundler].versions) {
    // Metro is a dependency of React Native's packages, not of the app.
    const from = name === 'metro' ? packageDir(app, '@react-native/metro-config') : app;
    const dir = from && packageDir(from, name === 'metro' ? 'metro-config' : name);
    if (!dir) return null;
    found[name] = versionOf(dir);
  }
  return found;
}

// ---- Files of the app that change during a run

const changed = new Map();
function change(path, text) {
  if (!changed.has(path)) changed.set(path, existsSync(path) ? readFileSync(path, 'utf8') : null);
  writeFileSync(path, text);
}
function restore() {
  for (const [path, text] of changed) {
    if (text === null) rmSync(path, { force: true });
    else writeFileSync(path, text);
  }
  changed.clear();
}
function useCommandsOf(bundler, app) {
  const { commands } = BUNDLERS[bundler];
  const config = commands ? `{ commands: require('${commands}') }` : '{}';
  change(join(app, 'react-native.config.js'), `module.exports = ${config};\n`);
}

// ---- Processes

const work = mkdtempSync(join(tmpdir(), 'bench-rn-'));
/** The caches of the bundlers are here, so those of the user are neither used nor removed. */
function cacheOf(app, bundler, empty) {
  const dir = join(work, basename(app), bundler);
  if (empty) rmSync(dir, { recursive: true, force: true });
  mkdirSync(dir, { recursive: true });
  return dir;
}
const cli = (app) => join(packageDir(app, 'react-native'), 'cli.js');

let server = null;
const groupOf = (pid, signal) => {
  try {
    process.kill(-pid, signal);
    return true;
  } catch {
    return false;
  }
};
async function stopServer() {
  if (!server) return;
  const { pid } = server;
  server = null;
  groupOf(pid, 'SIGTERM');
  for (let i = 0; i < 50 && groupOf(pid, 0); i++) await wait(100);
  groupOf(pid, 'SIGKILL');
}

function run(command, args, extra = {}) {
  return new Promise((done, fail) => {
    const limits = { maxBuffer: 1 << 28, timeout: 900_000, ...extra };
    execFile(command, args, limits, (error, stdout, stderr) =>
      error
        ? fail(new Error(`${stderr}${stdout}`.trim().slice(-1200) || String(error)))
        : done(stdout),
    );
  });
}

/** Resident memory of the server and all its workers, in bytes. */
async function memory(pid) {
  const list = await run('ps', ['-axo', 'pgid=,rss=']);
  let kilobytes = 0;
  for (const line of list.split('\n')) {
    const [group, rss] = line.trim().split(/\s+/).map(Number);
    if (group === pid) kilobytes += rss;
  }
  return kilobytes * 1024;
}

// ---- What is measured

async function startServer(app, bundler, empty) {
  const args = [cli(app), 'start', '--port', options.port, '--no-interactive'];
  args.push(...(BUNDLERS[bundler].startArgs ?? []));
  if (empty) args.push('--reset-cache');
  const cache = cacheOf(app, bundler, empty);
  const started = performance.now();
  const child = spawn(process.execPath, args, {
    cwd: app,
    env: { ...process.env, TMPDIR: cache },
    stdio: ['ignore', 'pipe', 'pipe'],
    detached: true,
  });
  server = child;
  let output = '';
  for (const stream of [child.stdout, child.stderr]) stream.on('data', (data) => (output += data));
  while (!(await fetch(`http://${origin}/status`).catch(() => null))?.ok) {
    if (child.exitCode !== null || performance.now() - started > 120_000) {
      throw new Error(`the server did not start: ${output.slice(-1000)}`);
    }
    await wait(20);
  }
  const response = await fetch(bundleUrl, { signal: AbortSignal.timeout(900_000) });
  const text = await response.text();
  const ms = performance.now() - started;
  if (!response.ok) throw new Error(`no bundle: ${text.slice(0, 1000)}`);
  return { ms, bytes: Buffer.byteLength(text), pid: child.pid };
}

async function measureSaves(app, bundler) {
  const { socket: path, hello, isUpdate, isError, announces } = BUNDLERS[bundler];
  const file = join(app, options.edit);
  const text = readFileSync(file, 'utf8');
  const socket = new WebSocket(`ws://${origin}${path}`);
  let receive = () => {};
  socket.onmessage = ({ data }) => receive(String(data), performance.now());
  await new Promise((done, fail) => {
    socket.onopen = done;
    socket.onerror = () => fail(new Error('no connection for updates'));
  });
  if (hello) socket.send(JSON.stringify(hello));
  await wait(3000);
  const times = [];
  // The first ones also warm up the bundler.
  for (let i = -3; i < saves; i++) {
    const mark = `bench-${i + 3}-`;
    const update = new Promise((done, fail) => {
      const limit = setTimeout(() => fail(new Error('no update within 60 s')), 60_000);
      receive = (data, at) => {
        const message = JSON.parse(data);
        if (isError(message)) fail(new Error(`error instead of an update: ${data.slice(0, 600)}`));
        if (!isUpdate(message) || (!announces && !data.includes(mark))) return;
        clearTimeout(limit);
        done(at);
      };
    });
    const saved = performance.now();
    change(file, `${text}\nglobalThis.__bench = '${mark}';\n`);
    const ms = (await update) - saved;
    if (i >= 0) times.push(ms);
    await wait(400);
  }
  socket.close();
  return times;
}

async function measureRelease(app, bundler) {
  const cache = cacheOf(app, `${bundler}-release`, true);
  const js = join(cache, 'main.jsbundle.js');
  const map = `${js}.map`;
  const args = [cli(app), 'bundle', '--platform', platform, '--dev', 'false', '--minify', 'false'];
  args.push('--entry-file', entry, '--bundle-output', js, '--sourcemap-output', map);
  args.push('--assets-dest', join(cache, 'assets'), '--reset-cache');
  mkdirSync(join(cache, 'assets'));
  const started = performance.now();
  await run(process.execPath, args, { cwd: app, env: { ...process.env, TMPDIR: cache } });
  const result = {
    ms: performance.now() - started,
    js: statSync(js).size,
    map: statSync(map).size,
  };
  const compiler = hermesc(app);
  if (compiler) {
    const bytecode = join(cache, 'main.jsbundle');
    // Without a source map the debug information stays in the bytecode, so one is asked for.
    const flags = ['-w', '-emit-binary', '-max-diagnostic-width=80', '-O', '-output-source-map'];
    await run(compiler, [...flags, '-out', bytecode, js]);
    result.bytecode = statSync(bytecode).size;
  }
  rmSync(cache, { recursive: true, force: true });
  return result;
}
function hermesc(app) {
  const system = { darwin: 'osx-bin', linux: 'linux64-bin', win32: 'win64-bin' }[process.platform];
  const native = packageDir(app, 'react-native');
  const own = packageDir(native, 'hermes-compiler');
  const places = [own && join(own, 'hermesc'), join(native, 'sdks/hermesc')].filter(Boolean);
  return places.map((dir) => join(dir, system, 'hermesc')).find((path) => existsSync(path));
}

// ---- The runs

const report = {
  kind: 'react-native',
  date: new Date().toISOString(),
  machine: machine(),
  settings: { runs, saves, platform, loadAtStart: loadavg()[0] },
  apps: [],
};

async function measure(app, bundler) {
  const sample = { busy: [] };
  useCommandsOf(bundler, app);
  try {
    sample.busy.push(await quiet(maxBusy));
    sample.emptyCache = (await startServer(app, bundler, true)).ms;
    // Metro writes its cache after it has answered.
    await wait(3000);
    await stopServer();
    sample.busy.push(await quiet(maxBusy));
    const { ms, bytes, pid } = await startServer(app, bundler, false);
    sample.warmCache = ms;
    sample.devBytes = bytes;
    sample.memoryAfterStart = await memory(pid);
    sample.saves = await measureSaves(app, bundler);
    sample.memoryAfterSaves = await memory(pid);
    await stopServer();
    restore();
    useCommandsOf(bundler, app);
    sample.busy.push(await quiet(maxBusy));
    sample.release = await measureRelease(app, bundler);
    return sample;
  } finally {
    await stopServer();
    restore();
  }
}

const ROWS = [
  ['개발 서버를 켜서 첫 번들까지, 빈 캐시', 'ms', (s) => s.emptyCache],
  ['개발 서버를 켜서 첫 번들까지, 남아 있는 캐시', 'ms', (s) => s.warmCache],
  ['저장에서 갱신 메시지까지', 'ms', (s) => median(s.saves), 'announces'],
  ['첫 번들 뒤의 메모리', 'bytes', (s) => s.memoryAfterStart],
  ['저장한 뒤의 메모리', 'bytes', (s) => s.memoryAfterSaves],
  ['릴리스 번들, 빈 캐시', 'ms', (s) => s.release.ms],
  ['릴리스 JavaScript', 'bytes', (s) => s.release.js],
  ['릴리스 Hermes 바이트코드', 'bytes', (s) => s.release.bytecode],
  ['릴리스 소스맵', 'bytes', (s) => s.release.map],
];
/** The same in every run. */
const EXACT = ['릴리스 JavaScript', '릴리스 Hermes 바이트코드', '릴리스 소스맵'];

function writeResults() {
  mkdirSync(out, { recursive: true });
  writeFileSync(join(out, 'results.json'), `${JSON.stringify(report, null, 2)}\n`);
  const { cpu, cores, memoryGB, system, node } = report.machine;
  const lines = [
    '# React Native 번들러',
    '',
    `${report.date}. ${cpu}, 코어 ${cores}개, ${memoryGB} GB, ${system}, Node.js ${node}. 시작할 때 부하 ${report.settings.loadAtStart.toFixed(1)}.`,
    '',
    `번갈아 최대 ${runs}번 잰 값의 중앙값(가장 낮은 값~가장 높은 값)이다. 저장은 한 번 잴 때 ${saves}번 하고 그 중앙값을 쓴다. 릴리스 번들은 Hermes를 쓰는 Xcode 빌드처럼 압축하지 않는다. 메모리는 서버와 작업 프로세스가 차지한 물리 메모리이고, 같이 쓰는 부분은 여러 번 센다.`,
  ];
  for (const app of report.apps) {
    const measured = Object.entries(app.bundlers).filter(([, { samples }]) => samples.length > 0);
    lines.push('', `## ${app.name} (React Native ${app.reactNative})`, '');
    if (measured.length > 0) {
      const rows = ROWS.map(([title, unit, read, note]) => ({
        title,
        unit,
        exact: EXACT.includes(title),
        values: Object.fromEntries(
          measured.map(([name, { samples }]) => [
            name,
            samples.map(read).filter((value) => value !== undefined),
          ]),
        ),
        notes: Object.fromEntries(
          measured.filter(([name]) => note && BUNDLERS[name][note]).map(([name]) => [name, 1]),
        ),
      }));
      const heads = measured.map(([name, { versions }]) => ({ name, versions }));
      lines.push(...table(heads, rows));
    }
    for (const [name, { problem }] of Object.entries(app.bundlers)) {
      if (problem) lines.push('', `${name}: ${problem.replace(/\s+/g, ' ').slice(0, 300)}`);
    }
  }
  if (lines.some((line) => line.includes('[1]'))) {
    lines.push('', '[1] 갱신이 있다고 알리기만 한다. 앱이 그 뒤에 코드를 따로 받는다.');
  }
  writeFileSync(join(out, 'results.md'), `${lines.join('\n')}\n`);
}

for (const signal of ['SIGINT', 'SIGTERM']) {
  process.on(signal, () => {
    if (server) groupOf(server.pid, 'SIGKILL');
    restore();
    rmSync(work, { recursive: true, force: true });
    process.exit(1);
  });
}

let code = 0;
try {
  for (const argument of options.app) {
    const [, name, path] = /^(?:([^=/]+)=)?(.+)$/.exec(argument);
    const app = resolve(path);
    const native = packageDir(app, 'react-native');
    if (!native) throw new Error(`${app} has no react-native`);
    const entryOf = { name: name ?? basename(app), reactNative: versionOf(native), bundlers: {} };
    report.apps.push(entryOf);
    for (const bundler of options.bundlers.split(',')) {
      const versions = versionsOf(app, bundler);
      const problem = versions ? undefined : 'not installed';
      entryOf.bundlers[bundler] = { versions, samples: [], problem };
    }
    // Round 0 fills the file cache of the system and does not count.
    for (let round = 0; round <= runs; round++) {
      const turn = Object.entries(entryOf.bundlers).filter(([, { problem }]) => !problem);
      if (round % 2) turn.reverse();
      for (const [bundler, result] of turn) {
        try {
          const sample = await measure(app, bundler);
          if (round > 0) result.samples.push(sample);
          const { emptyCache, warmCache, saves: times, release } = sample;
          console.log(
            `${entryOf.name} ${bundler} ${round || 'warm-up'}: ${[emptyCache, warmCache, median(times), release.ms].map((ms) => `${Math.round(ms)} ms`).join(', ')}`,
          );
        } catch (error) {
          if (error instanceof Busy) throw error;
          result.problem = String(error.message ?? error);
          console.log(`${entryOf.name} ${bundler}: ${result.problem}`);
        }
        writeResults();
      }
    }
  }
} catch (error) {
  code = error instanceof Busy ? 3 : 1;
  console.error(error instanceof Busy ? 'Other work keeps the machine busy. Stopped.' : error);
} finally {
  await stopServer();
  restore();
  rmSync(work, { recursive: true, force: true });
}
if (report.apps.length > 0) {
  writeResults();
  console.log(`\n${readFileSync(join(out, 'results.md'), 'utf8')}`);
}
process.exit(code);
