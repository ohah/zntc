// Runs a small app on an iOS simulator against the ZNTC dev server, and as a release bundle
// without a server. See "iOS 시뮬레이터 스모크" in docs/TESTING.md.
//
//   node scripts/rn-ios-smoke/run.mts --project <app> --device <udid> --debug <Debug .app>
//     [--release <Release .app>] [--metro] [--shots <dir>] [--runs 5] [--patience 1]
//
// On a busy machine, --patience 4 multiplies every time limit. The measured times mean nothing then.

import { execFile, spawn, type ChildProcess } from 'node:child_process';
import {
  cpSync,
  existsSync,
  mkdirSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from 'node:fs';
import { createServer } from 'node:http';
import { loadavg } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import { crc32, deflateSync } from 'node:zlib';

const { values: options } = parseArgs({
  options: {
    project: { type: 'string' },
    device: { type: 'string' },
    debug: { type: 'string' },
    release: { type: 'string' },
    metro: { type: 'boolean', default: false },
    shots: { type: 'string' },
    runs: { type: 'string', default: '5' },
    port: { type: 'string', default: '18081' },
    patience: { type: 'string', default: '1' },
  },
});
if (!options.project || !options.device || !options.debug) {
  console.error('needs --project, --device and --debug');
  process.exit(2);
}
const project = resolve(options.project);
const device = options.device;
const port = Number(options.port);
const controlPort = port + 1;
const shots = resolve(options.shots ?? join(project, '.smoke-shots'));
const smoke = join(project, 'smoke');
const here = dirname(fileURLToPath(import.meta.url));
const patience = Number(options.patience);
const pause = (ms: number) => new Promise<void>((done) => setTimeout(done, ms));
/** For something to happen that tells nobody. */
const wait = (ms: number) => pause(ms * patience);

// ---- What the app tells, and what it is told

type Report = { event: string; at: number; [key: string]: unknown };
let reports: Report[] = [];
let commands: string[] = [];
const control = createServer((req, res) => {
  if (req.url === '/command') {
    // Answered as soon as there is one, or empty after a while.
    const started = Date.now();
    const timer = setInterval(() => {
      if (!commands.length && Date.now() - started < 5000) return;
      clearInterval(timer);
      res.end(JSON.stringify({ command: commands.shift() ?? null }));
    }, 30);
    req.on('close', () => clearInterval(timer));
    return;
  }
  let body = '';
  req.on('data', (chunk) => (body += chunk));
  req.on('end', () => {
    reports.push(JSON.parse(body));
    res.end('{}');
  });
});

async function until<T>(what: string, find: () => T | undefined | false, ms = 20_000): Promise<T> {
  ms *= patience;
  for (const end = Date.now() + ms; Date.now() < end; await pause(50)) {
    const found = find();
    if (found) return found;
  }
  throw new Error(
    `no ${what} within ${ms / 1000} s. Last reports: ${JSON.stringify(reports.slice(-4))}`,
  );
}
const seen = (event: string, match: (report: Report) => boolean = () => true) =>
  reports.find((report) => report.event === event && match(report));

// ---- The simulator. A call can hang when the machine is busy, so every one has a limit.

function simctl(args: string[], ms = 60_000): Promise<string> {
  return new Promise((done, fail) => {
    execFile('xcrun', ['simctl', ...args], { timeout: ms * patience }, (error, stdout, stderr) => {
      if (!error) done(stdout);
      else fail(new Error(`simctl ${args[0]} ${error.killed ? 'timed out' : 'failed'}: ${stderr}`));
    });
  });
}
const bundleId = (app: string) =>
  new Promise<string>((done, fail) => {
    const plist = join(app, 'Info.plist');
    execFile('plutil', ['-extract', 'CFBundleIdentifier', 'raw', plist], (error, stdout) =>
      error ? fail(error) : done(stdout.trim()),
    );
  });
const launch = (id: string) => simctl(['launch', '--terminate-running-process', device, id]);
let taken: string[] = [];
const shot = async (name: string) => {
  await simctl(['io', device, 'screenshot', join(shots, `${name}.png`)], 20_000);
  taken.push(`${name}.png`);
};

/** A device can be "booted" for minutes without ever being able to open an app. */
async function boot(): Promise<void> {
  await simctl(['shutdown', device]).catch(() => {});
  await simctl(['bootstatus', device, '-b'], 150_000);
  // Right after the boot the first launches hang.
  await wait(20_000);
  await shot('00-booted');
}

// ---- The app under test

function png(size: number, [r, g, b]: number[]): Buffer {
  const chunk = (type: string, data: Buffer) => {
    const body = Buffer.concat([Buffer.from(type), data]);
    const out = Buffer.alloc(body.length + 8);
    out.writeUInt32BE(data.length, 0);
    body.copy(out, 4);
    out.writeUInt32BE(crc32(body), body.length + 4);
    return out;
  };
  const header = Buffer.alloc(13);
  header.writeUInt32BE(size, 0);
  header.writeUInt32BE(size, 4);
  header.set([8, 2], 8);
  const row = Buffer.concat([
    Buffer.from([0]),
    Buffer.concat(Array(size).fill(Buffer.from([r!, g!, b!]))),
  ]);
  const pixels = deflateSync(Buffer.concat(Array(size).fill(row)));
  const signature = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
  return Buffer.concat([
    signature,
    chunk('IHDR', header),
    chunk('IDAT', pixels),
    chunk('IEND', Buffer.alloc(0)),
  ]);
}

function writeApp(): void {
  rmSync(smoke, { recursive: true, force: true });
  cpSync(join(here, 'app'), smoke, { recursive: true });
  change('control.ts', '__SMOKE_PORT__', String(controlPort));
  for (const scale of [1, 2, 3]) {
    writeFileSync(
      join(smoke, `scaled${scale === 1 ? '' : `@${scale}x`}.png`),
      png(20 * scale, [0, 90 * scale - 20, 200]),
    );
  }
  writeFileSync(join(smoke, 'only3x@3x.png'), png(60, [220, 60, 60]));
  // Several steps read what the app logs, and a project can switch that off.
  const name = ['ts', 'js']
    .map((ending) => `zntc.config.${ending}`)
    .find((n) => existsSync(join(project, n)));
  const base = name ? `import base from '../${name}';` : 'const base = {};';
  writeFileSync(
    join(smoke, 'zntc.config.mjs'),
    `${base}
export default async (env) => {
  const own = typeof base === 'function' ? await base(env) : base;
  return { ...own, server: { ...own.server, forwardClientLogs: true } };
};
`,
  );
}

function change(file: string, from: string, to: string): void {
  const path = join(smoke, file);
  const text = readFileSync(path, 'utf8');
  if (!text.includes(from)) throw new Error(`${file} has no ${JSON.stringify(from)}`);
  writeFileSync(
    path,
    text.replace(from, () => to),
  );
}

// ---- The dev server

let server: ChildProcess | undefined;
let output = '';
async function startServer(): Promise<void> {
  const cli = join(project, 'node_modules/@zntc/core/bin/zntc.mjs');
  const args = [
    cli,
    'dev',
    'smoke/index.js',
    '--platform=react-native',
    '--rn-platform=ios',
    '--config=smoke/zntc.config.mjs',
    `--port=${port}`,
  ];
  server = spawn(process.execPath, args, {
    cwd: project,
    env: { ...process.env, ZNTC_DEBUG_SYMBOLICATE: '1' },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  for (const stream of [server.stdout!, server.stderr!])
    stream.on('data', (data) => (output += data));
  for (const end = Date.now() + 60_000 * patience; Date.now() < end; await pause(200)) {
    const status = await fetch(`http://localhost:${port}/status`).catch(() => null);
    if (status?.ok) return;
  }
  throw new Error(`the dev server did not start:\n${output.slice(-2000)}`);
}
async function stopServer(): Promise<void> {
  if (!server || server.exitCode !== null || server.signalCode !== null) return;
  const ended = new Promise((done) => server!.once('exit', done));
  server.kill('SIGTERM');
  const late = setTimeout(() => server!.kill('SIGKILL'), 5000);
  await ended;
  clearTimeout(late);
}

// ---- Steps

const results: { name: string; ok: boolean; detail: string; shots: string[] }[] = [];
const version = (name: string): string => {
  const path = join(project, 'node_modules', name, 'package.json');
  return existsSync(path) ? `${name} ${JSON.parse(readFileSync(path, 'utf8')).version}` : '';
};
const versions = ['react-native', '@zntc/core', '@zntc/react-native', 'metro']
  .map(version)
  .filter(Boolean)
  .join(', ');
const loadAtStart = loadavg()[0]!.toFixed(1);

function writeReport(): void {
  const passed = results.filter((result) => result.ok).length;
  const lines = [
    '# React Native on the iOS simulator',
    '',
    `${passed} of ${results.length} steps passed. Project: ${project}. Date: ${new Date().toISOString()}.`,
    `${versions}. Load of the machine: ${loadAtStart} at the start, ${loadavg()[0]!.toFixed(1)} at the end.`,
    '',
    '| | Step | Detail | Screenshots |',
    '| --- | --- | --- | --- |',
  ];
  for (const { name, ok, detail, shots } of results) {
    const text = detail.replace(/\s+/g, ' ').replaceAll('|', '\\|').slice(0, 400);
    const links = shots.map((file) => `[${file}](${file})`).join(' ');
    lines.push(`| ${ok ? 'pass' : '**FAIL**'} | ${name} | ${text} | ${links} |`);
  }
  writeFileSync(join(shots, 'report.md'), `${lines.join('\n')}\n`);
}

async function step(name: string, run: () => Promise<string | void>): Promise<boolean> {
  const started = Date.now();
  taken = [];
  let ok = true;
  let detail = '';
  try {
    detail = (await run()) ?? '';
  } catch (error) {
    ok = false;
    detail = String(error);
    await shot(`failed-${results.length + 1}`).catch(() => {});
  }
  results.push({ name, ok, detail, shots: taken });
  console.log(`${ok ? 'ok   ' : 'FAIL '} ${name} (${Date.now() - started} ms) ${detail}`);
  // After every step, so that a run that is cut short leaves one too.
  writeReport();
  return ok;
}

/** Saves a change and waits until the new text is on the screen. */
async function showsText(text: string, count: number): Promise<void> {
  const label = await until(`label "${text}"`, () => seen('label', (r) => r.text === text));
  if (label.count !== count)
    throw new Error(`the state is lost: count ${label.count}, not ${count}`);
}

async function dev(): Promise<void> {
  const id = await bundleId(options.debug!);
  const ready = await step('installs the app and starts the dev server', async () => {
    await simctl(['install', device, options.debug!], 120_000);
    const location = `localhost:${port}`;
    await simctl(['spawn', device, 'defaults', 'write', id, 'RCT_jsLocation', location]);
    await startServer();
  });
  if (!ready) return;
  const open = async () => {
    reports = [];
    await launch(id);
    await until('first render', () => seen('label'), 60_000);
  };
  const first = await step('renders from the dev server', async () => {
    await open();
    await wait(1500);
    await shot('01-first');
    // Red and yellow boxes start as console output, which the client forwards.
    const loud = output.split('\n').filter((line) => /\b(WARN|ERROR)\b/.test(line));
    if (loud.length) throw new Error(`warnings or errors: ${loud.join(' | ').slice(0, 800)}`);
  });
  if (!first) return;

  await step('loads images by scale, and JSON', async () => {
    const widths = [];
    for (const index of [0, 1]) {
      const image = await until(`image ${index}`, () => seen('image', (r) => r.index === index));
      if (image.error) throw new Error(`image ${index}: ${image.error}`);
      widths.push(image.width);
    }
    const state = await until('state', () => seen('state'));
    if (state.json !== 'text from JSON') throw new Error(`JSON: ${state.json}`);
    return `widths ${widths.join(', ')}`;
  });
  await step('Fast Refresh keeps the state', async () => {
    commands.push('add', 'add');
    await until('count 2', () => seen('label', (r) => r.count === 2));
    change('Label.tsx', 'first text', 'second text');
    await showsText('second text', 2);
    await shot('02-refreshed');
  });
  await step('a syntax error is shown and goes away', async () => {
    change('Label.tsx', 'const text =', 'const text = = ');
    await wait(3000);
    // Only the screenshot tells whether the message is readable.
    await shot('03-syntax-error');
    change('Label.tsx', "= =  'second text'", "= 'third text'");
    await showsText('third text', 2);
    await wait(1000);
    await shot('04-repaired');
  });
  await step('a new file and import keep the state', async () => {
    writeFileSync(join(smoke, 'extra.ts'), "export const extra = 'fourth text';\n");
    change(
      'Label.tsx',
      "import { report } from './control';",
      "import { report } from './control';\nimport { extra } from './extra';",
    );
    change('Label.tsx', "'third text'", 'extra');
    await showsText('fourth text', 2);
  });
  await step('forwards console.log', async () => {
    commands.push('log');
    await until('log line', () => output.includes('smoke: log'));
  });
  await step('loads a module with import()', async () => {
    commands.push('lazy');
    await until('lazy text', () => seen('state', (r) => r.lazy === 'lazy module'));
  });
  await step('a thrown error points to the source', async () => {
    const line =
      readFileSync(join(smoke, 'App.tsx'), 'utf8')
        .split('\n')
        .findIndex((text) => text.includes('throw new Error')) + 1;
    commands.push('throw');
    await until(`frame at App.tsx:${line}`, () =>
      new RegExp(`out: file=\\S*smoke/App\\.tsx line=${line}\\b`).test(output),
    );
    await wait(1500);
    await shot('05-thrown');
  });
  await step('reloads on request', async () => {
    reports = [];
    await fetch(`http://localhost:${port}/reload`, { method: 'POST' });
    await until('render after the reload', () => seen('label', (r) => r.count === 0));
  });
  await step('says when the server is gone, and connects to the next one', async () => {
    await stopServer();
    await wait(2000);
    await shot('06-disconnected');
    await startServer();
    await open();
    change('Label.tsx', 'fontSize: 24', 'fontSize: 25');
    const label = await until(
      'update after the restart',
      () => reports.filter((r) => r.event === 'label')[1],
    );
    if (label.count !== 0) throw new Error(`count ${label.count}`);
  });
  await stopServer();
}

function run(command: string, args: string[]): Promise<void> {
  return new Promise((done, fail) => {
    const limits = { cwd: project, maxBuffer: 1 << 28, timeout: 300_000 * patience };
    execFile(command, args, limits, (error, stdout, stderr) =>
      error ? fail(new Error(`${command} ${args[0]}: ${(stderr || stdout).slice(-1500)}`)) : done(),
    );
  });
}

/** A copy of the release app with the bundle of the smoke app, made as the Xcode phase does it. */
async function releaseApp(bundler: 'zntc' | 'metro'): Promise<string> {
  const out = join(shots, `release-${bundler}`);
  rmSync(out, { recursive: true, force: true });
  const app = join(out, 'App.app');
  cpSync(options.release!, app, { recursive: true });
  rmSync(join(app, 'assets'), { recursive: true, force: true });
  const js = join(out, 'main.js');
  const args = [
    'bundle',
    '--platform',
    'ios',
    '--dev',
    'false',
    '--minify',
    'false',
    '--entry-file',
    'smoke/index.js',
  ];
  args.push('--bundle-output', js, '--assets-dest', app);
  const config = join(project, 'react-native.config.js');
  const text = existsSync(config) ? readFileSync(config, 'utf8') : null;
  try {
    // The commands of ZNTC are switched on by this file.
    if (bundler === 'metro' && text !== null) writeFileSync(config, 'module.exports = {};\n');
    await run(process.execPath, ['node_modules/react-native/cli.js', ...args, '--reset-cache']);
  } finally {
    if (text !== null) writeFileSync(config, text);
  }
  const hermesc = [
    'node_modules/hermes-compiler/hermesc/osx-bin/hermesc',
    'node_modules/react-native/sdks/hermesc/osx-bin/hermesc',
  ].find((path) => existsSync(join(project, path)));
  await run(join(project, hermesc!), [
    '-w',
    '-emit-binary',
    '-O',
    '-out',
    join(app, 'main.jsbundle'),
    js,
  ]);
  return app;
}

async function release(): Promise<void> {
  const id = await bundleId(options.release!);
  const apps: Record<string, string> = {};
  for (const bundler of options.metro ? (['zntc', 'metro'] as const) : (['zntc'] as const)) {
    await step(`builds a release bundle with ${bundler}`, async () => {
      apps[bundler] = await releaseApp(bundler);
      return `${statSync(join(apps[bundler], 'main.jsbundle')).size} bytes of bytecode`;
    });
  }
  const times: Record<string, number[]> = {};
  for (let round = 0; round < Number(options.runs); round++) {
    for (const [bundler, app] of Object.entries(apps)) {
      const ok = await step(
        `release ${bundler}, run ${round + 1}, starts without a server`,
        async () => {
          await simctl(['uninstall', device, id]).catch(() => {});
          await simctl(['install', device, app], 120_000);
          await wait(3000);
          reports = [];
          const started = Date.now();
          await launch(id);
          const label = await until('first render', () => seen('label'), 60_000);
          (times[bundler] ??= []).push(label.at - started);
          await until('image', () => seen('image', (r) => r.index === 0 && !r.error));
          if (round === 0) await shot(`07-release-${bundler}`);
          return `${label.at - started} ms from launch to first render`;
        },
      );
      if (!ok) return;
    }
  }
  for (const [bundler, list] of Object.entries(times)) {
    await step(`time to the first render with ${bundler}`, async () => {
      const sorted = [...list].sort((a, b) => a - b);
      return `median ${sorted[sorted.length >> 1]} ms, runs ${list.join(' ')}`;
    });
  }
}

async function cleanUp(): Promise<void> {
  await stopServer();
  writeFileSync(join(shots, 'server.log'), output);
  control.closeAllConnections();
  control.close();
  rmSync(smoke, { recursive: true, force: true });
  await simctl(['shutdown', device]).catch(() => {});
}
for (const signal of ['SIGINT', 'SIGTERM'] as const) {
  process.once(signal, () => void cleanUp().finally(() => process.exit(130)));
}

mkdirSync(shots, { recursive: true });
try {
  await new Promise<void>((done) => control.listen(controlPort, done));
  if (await step('the device boots', boot)) {
    writeApp();
    await dev();
    await stopServer();
    if (options.release) {
      writeApp();
      await release();
    }
  }
} finally {
  await cleanUp();
}
const failed = results.filter((result) => !result.ok).length;
console.log(
  `${results.length - failed} of ${results.length} steps passed. Report: ${join(shots, 'report.md')}`,
);
process.exit(failed ? 1 : 0);
