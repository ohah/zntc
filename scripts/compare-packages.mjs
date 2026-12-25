#!/usr/bin/env node
// Bundles real packages, runs every output in Node and compares what the package exports with
// Node itself and with a published version. See "실제 패키지 비교" in docs/TESTING.md.
//
//   node scripts/compare-packages.mjs [--only react,axios] [--modes browser+esm,node+cjs] [--jobs 3]
//     [--core packages/core] [--addon <file>] [--max-growth 2%] [--details] [--keep <dir>]
//     [--packages <folder with package.json and node_modules>]
//     [--against <folder of another @zntc/core>] [--against-addon <file>]
//     [--json <file>]     saves all results
//     [--from <file>]     evaluates saved results and builds nothing
//
// The packages are installed on their own, in the versions of a lockfile:
//
//   bun install --frozen-lockfile --ignore-scripts --cwd scripts/compare-packages
//
// Exits with 1 when something is wrong that the other version gets right, when the output grew
// more than --max-growth, when Node cannot load a package that is not in "skipped" of
// compare-packages.json, and when an entry of that file is not needed any more.

import { spawn } from 'node:child_process';
import * as fs from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { parseArgs } from 'node:util';

const root = resolve(import.meta.dirname, '..');
const { values: options } = parseArgs({
  options: {
    only: { type: 'string' },
    modes: { type: 'string' },
    jobs: { type: 'string', default: '3' },
    core: { type: 'string', default: join(root, 'packages/core') },
    addon: { type: 'string' },
    against: { type: 'string' },
    'against-addon': { type: 'string' },
    'max-growth': { type: 'string', default: '2%' },
    details: { type: 'boolean', default: false },
    keep: { type: 'string' },
    json: { type: 'string' },
    from: { type: 'string' },
    packages: { type: 'string', default: join(import.meta.dirname, 'compare-packages') },
    // One share of the packages for one version, in a process of its own.
    worker: { type: 'string' },
  },
});
const KINDS = ['static', 'dynamic', 'require'];

// ---------------------------------------------------------------------------------------------
// What is built

function allModes() {
  const all = [];
  for (const platform of ['browser', 'node']) {
    for (const minify of [false, true]) {
      all.push(
        { platform, format: 'esm', minify },
        { platform, format: 'esm', splitting: true, minify },
      );
      all.push({ platform, format: 'cjs', minify }, { platform, format: 'iife', minify });
    }
    all.push(
      { platform, format: 'esm', target: 'es5' },
      { platform, format: 'iife', target: 'es5' },
    );
  }
  return all;
}
const modeName = (mode) =>
  [mode.platform, mode.format, mode.splitting && 'splitting', mode.minify && 'minify', mode.target]
    .filter(Boolean)
    .join('+');
const MODES = allModes().filter(
  (mode) => options.modes?.split(',').includes(modeName(mode)) ?? true,
);

/** Top-level await only exists in ES modules. */
const entryFile = (index, kind, format) =>
  `${index}.${kind === 'dynamic' && format !== 'esm' ? 'then' : kind}.${kind === 'require' ? 'cjs' : 'mjs'}`;

/** An output must not find the packages. What it does not contain is missing for its users, too. */
const inputs = (work) => join(work, 'in');

function writeEntries(work, packages) {
  fs.mkdirSync(inputs(work));
  fs.symlinkSync(resolve(options.packages, 'node_modules'), join(inputs(work), 'node_modules'));
  for (const [index, { name }] of packages.entries()) {
    // With a slash it is the package, not the module of Node with the same name.
    const from = JSON.stringify(/^(buffer|events|process|util)$/.test(name) ? `${name}/` : name);
    const write = (kind, code) =>
      fs.writeFileSync(join(inputs(work), `${index}.${kind}`), `${code}\n`);
    write('static.mjs', `import * as m from ${from}; __report(m);`);
    write('dynamic.mjs', `const m = await import(${from}); __report(m);`);
    write('then.mjs', `import(${from}).then(__report);`);
    write('require.cjs', `__report(require(${from}));`);
  }
  fs.writeFileSync(join(work, 'report.cjs'), REPORT);
}

/** Loaded before each output. Prints the names of the package and what kind of value each has. */
const REPORT = `
const kindOf = (value) => value === null ? 'null'
  : typeof value === 'object' || typeof value === 'function' || typeof value === 'symbol' ? typeof value
  : typeof value + ':' + String(value).slice(0, 30);
const namesOf = (value) => {
  const names = {};
  if (value === null || (typeof value !== 'object' && typeof value !== 'function')) return names;
  for (const name of Object.keys(value).sort()) {
    if (name === '__esModule' || name === 'module.exports') continue;
    try { names[name] = kindOf(value[name]); } catch (error) { names[name] = 'throws ' + error.name; }
  }
  return names;
};
const print = (result) => { require('fs').writeSync(1, '\\n@@' + JSON.stringify(result) + '\\n'); process.exit(0); };
globalThis.__report = (exported) => {
  let value;
  try { value = exported?.default; } catch (error) { value = 'throws ' + error.name; }
  print({ names: namesOf(exported), default: kindOf(value), defaultNames: namesOf(value) });
};
process.on('uncaughtException', (error) => print({ error: (error?.name + ': ' + error?.message).split('\\n')[0].slice(0, 140) }));
`;

const packageOf = (name) => name.match(/^(@[^/]+\/)?[^/]+/)[0];

/** Another version, or none, would compare something else than the last run. */
function checkVersions(names) {
  const read = (...path) => JSON.parse(fs.readFileSync(join(options.packages, ...path), 'utf8'));
  const { dependencies } = read('package.json');
  const wrong = [...new Set(names.map(packageOf))].flatMap((name) => {
    if (!dependencies[name]) return [`${name} is not in ${join(options.packages, 'package.json')}`];
    if (!fs.existsSync(join(options.packages, 'node_modules', name)))
      return [`${name} is not installed`];
    const { version } = read('node_modules', name, 'package.json');
    return version === dependencies[name]
      ? []
      : [`${name} is ${version}, not ${dependencies[name]}`];
  });
  if (wrong.length === 0) return;
  const install = 'bun install --frozen-lockfile --ignore-scripts --cwd scripts/compare-packages';
  throw new Error(`the packages are not ready, run "${install}":\n  ${wrong.join('\n  ')}`);
}

/** What Node shows for a package. A mode of Node in which the package fails says nothing. */
const references = (nodes, name, kind) =>
  nodes.map((node) => node[`${name}|${kind}`]).filter((result) => result && !result.error);

// ---------------------------------------------------------------------------------------------
// One engine: this file again, once for each job. A crash of the compiler ends such a process; the
// next one goes on behind the build that caused it.

function runEngine(engine, jobs, work) {
  const shards = Array.from({ length: jobs }, async (_, shard) => {
    const log = join(work, `${engine.name}.${shard}.jsonl`);
    const job = JSON.stringify({ ...engine, work, shard, jobs, log });
    const args = [import.meta.filename, '--worker', job];
    if (options.modes) args.push('--modes', options.modes);
    if (options.keep) args.push('--keep', options.keep);
    for (let done = false, last; !done; ) {
      const child = spawn(process.execPath, args, {
        env: { ...process.env, ...engine.env },
        stdio: ['ignore', 'ignore', 'pipe'],
      });
      let stderr = '';
      child.stderr.on('data', (data) => (stderr += data));
      const code = await new Promise((exit) => child.on('close', exit));
      done = code === 0;
      if (done) break;
      const current = fs.existsSync(`${log}.now`) ? fs.readFileSync(`${log}.now`, 'utf8') : '';
      if (!current || current === last)
        throw new Error(`${engine.name} does not start:\n${stderr}`);
      last = current;
      const reason = stderr.match(/panic: ([^\n]*)/)?.[1] ?? `exit code ${code}`;
      fs.appendFileSync(
        log,
        `${JSON.stringify([current, { build: `the compiler crashed: ${reason}` }])}\n`,
      );
    }
    return fs
      .readFileSync(log, 'utf8')
      .split('\n')
      .filter(Boolean)
      .map((line) => JSON.parse(line));
  });
  return Promise.all(shards).then((lists) => Object.fromEntries(lists.flat()));
}

async function work({ name: engine, core: from, addon, work: folder, shard, jobs, log }) {
  const packages = JSON.parse(fs.readFileSync(join(folder, 'packages.json'), 'utf8'));
  if (!fs.existsSync(log)) fs.writeFileSync(log, '');
  const lines = fs.readFileSync(log, 'utf8').split('\n').filter(Boolean);
  const known = new Set(lines.map((line) => JSON.parse(line)[0]));
  const put = (id, result) => fs.appendFileSync(log, `${JSON.stringify([id, result])}\n`);
  const core = from && (await import(pathToFileURL(join(from, 'dist/index.js')).href));
  if (core) {
    core.init(addon);
    const loaded = process.report
      .getReport()
      .sharedObjects.filter((path) => path.endsWith('.node'));
    fs.writeFileSync(join(folder, `${engine}.loaded`), loaded.join());
  }

  const running = new Set();
  const later = async (id, { main, size }, cwd, then) => {
    while (running.size >= 3) await Promise.race(running);
    const task = run(main, cwd, folder).then((result) => (put(id, { ...result, size }), then?.()));
    running.add(task);
    task.finally(() => running.delete(task));
  };
  for (let index = shard; index < packages.length; index += jobs) {
    const { name, kinds = KINDS } = packages[index];
    for (const mode of core ? MODES : [{ format: 'esm' }]) {
      for (const kind of kinds) {
        const id = core ? [name, kind, modeName(mode)].join('|') : [name, kind].join('|');
        const entry = join(inputs(folder), entryFile(index, kind, mode.format));
        if (known.has(id)) continue;
        if (!core) {
          await later(id, { main: entry }, folder);
          continue;
        }
        fs.writeFileSync(`${log}.now`, id);
        const parts = [engine, name.replaceAll('/', '_'), kind, modeName(mode)];
        const out = join(folder, 'out', parts.join('-'));
        const output = build(core, entry, out, mode);
        if (output.build) put(id, output);
        else {
          await later(id, output, folder, () => {
            if (!options.keep) fs.rmSync(out, { recursive: true, force: true });
          });
        }
      }
    }
  }
  await Promise.all(running);
}

function build(core, entry, outdir, mode) {
  let result;
  try {
    result = core.buildSync({ entryPoints: [entry], outdir, write: false, ...mode });
  } catch (error) {
    return { build: firstLine(error.message) };
  }
  if (result.errors?.length)
    return { build: firstLine(result.errors[0].text ?? result.errors[0].message) };
  const name = entry.match(/(\d+\.\w+)\.\w+$/)[1];
  let main;
  let size = 0;
  for (const file of result.outputFiles) {
    const path = resolve(outdir, file.path);
    size += file.contents.length;
    fs.mkdirSync(dirname(path), { recursive: true });
    fs.writeFileSync(path, file.contents);
    if (path.endsWith(`/${name}.js`) || path.endsWith('/bundle.js')) main = path;
  }
  fs.writeFileSync(
    join(outdir, 'package.json'),
    JSON.stringify({ type: mode.format === 'esm' ? 'module' : 'commonjs' }),
  );
  return main ? { main, size } : { build: 'no output for the entry' };
}

function run(file, cwd, folder) {
  return new Promise((done) => {
    const child = spawn(
      process.execPath,
      ['--no-warnings', '-r', join(folder, 'report.cjs'), file],
      { cwd },
    );
    let stdout = '';
    let stderr = '';
    const timer = setTimeout(() => child.kill('SIGKILL'), 20_000);
    child.stdout.on('data', (data) => (stdout += data));
    child.stderr.on('data', (data) => (stderr += data));
    child.on('close', (code) => {
      clearTimeout(timer);
      const report = stdout.match(/\n@@(.*)\n/);
      const error = stderr.split('\n').find((line) => /Error/.test(line)) ?? `exit code ${code}`;
      done(report ? JSON.parse(report[1]) : { error: firstLine(error) });
    });
  });
}

const firstLine = (text) => String(text).split('\n')[0].slice(0, 160);

// ---------------------------------------------------------------------------------------------
// Comparison

const typeOf = (value) => value?.split(':')[0];

/** What a bundled package lacks compared to Node, or null. More names are fine: Node only finds the
 *  names of a CommonJS package that it can see without running it. */
function missing(result, node) {
  if (!result) return 'no result';
  if (result.build) return `does not build: ${result.build}`;
  if (result.error) return `does not run: ${result.error}`;
  for (const [name, kind] of Object.entries(node.names)) {
    if (name === 'default' || kind === 'undefined:undefined') continue;
    if (typeOf(result.names[name]) !== typeOf(kind))
      return `${name} is ${result.names[name] ?? 'missing'}, not ${typeOf(kind)}`;
  }
  if (typeOf(result.default) !== typeOf(node.default))
    return `default is ${result.default}, not ${typeOf(node.default)}`;
  for (const name of Object.keys(node.defaultNames))
    if (!(name in result.defaultNames)) return `default has no ${name}`;
  return null;
}

/** All ways to load a package show the same, whatever Node does: some packages have other files for
 *  bundlers than for Node. */
function differs(results, name, kind, mode) {
  const result = results[[name, kind, modeName(mode)].join('|')];
  const usual =
    results[[name, 'static', modeName({ platform: mode.platform, format: 'esm' })].join('|')];
  if (!result?.names || !usual?.names || kind === 'require') return null;
  for (const [export_, value] of Object.entries(usual.names)) {
    if (value === 'undefined:undefined') continue;
    if (typeOf(result.names[export_]) !== typeOf(value))
      return `${export_} is ${result.names[export_] ?? 'missing'}, but ${typeOf(value)} in "${kind === 'static' ? '' : 'static '}esm"`;
  }
  return null;
}

function problem(results, nodes, name, kind, mode) {
  const result = results[[name, kind, modeName(mode)].join('|')];
  const problems = references(nodes, name, kind).map((node) => missing(result, node));
  if (problems.every(Boolean)) {
    // Without a default of its own, the package has another file for ES modules.
    const own = results[[name, 'static', modeName(mode)].join('|')];
    const otherFile =
      kind !== 'require' &&
      result?.default === 'undefined:undefined' &&
      own?.default === result.default;
    if (!otherFile || !/^default/.test(problems[0])) return problems[0];
  }
  return differs(results, name, kind, mode);
}

function findRule(rules, text, name, kind, mode) {
  return rules.find(
    (rule) =>
      (!rule.packages || rule.packages.includes(name)) &&
      (!rule.kinds || rule.kinds.includes(kind)) &&
      (!rule.message || text.includes(rule.message)) &&
      Object.entries(rule.mode ?? {}).every(([key, value]) => mode[key] === value),
  );
}

async function main() {
  const unknown = options.modes
    ?.split(',')
    .find((name) => !allModes().some((mode) => modeName(mode) === name));
  if (unknown) {
    throw new Error(`no mode "${unknown}", there are ${allModes().map(modeName).join(', ')}`);
  }
  const list = JSON.parse(
    fs.readFileSync(join(import.meta.dirname, 'compare-packages.json'), 'utf8'),
  );
  const only = options.only?.split(',');
  const wanted = ({ name }) => !only || only.includes(name);
  const missingName = only?.find((name) => !list.packages.includes(name));
  if (missingName) throw new Error(`${missingName} is not in compare-packages.json`);
  if (options.from) {
    const { packages, nodes, ...results } = JSON.parse(fs.readFileSync(options.from, 'utf8'));
    process.exit(report(packages.filter(wanted), nodes, results, list) ? 0 : 1);
  }
  const core = resolve(options.core);
  const ours = { core, addon: options.addon && resolve(options.addon) };
  const other = {
    core: resolve(options.against ?? core),
    addon: options['against-addon'] && resolve(options['against-addon']),
  };
  // Only the addon of the published version is installed. It works with the JavaScript of this one.
  if (!options.against && !other.addon) {
    const published = `@zntc+core-${process.platform}-${process.arch}`;
    const store = join(root, 'node_modules/.bun');
    const newest = fs
      .readdirSync(store)
      .filter((dir) => dir.startsWith(`${published}@`))
      .sort((a, b) => a.localeCompare(b, 'en', { numeric: true }))
      .at(-1);
    if (!newest)
      throw new Error('no published version is installed: name one with --against-addon');
    other.addon = join(store, newest, 'node_modules', published.replace('+', '/'), 'zntc.node');
  }

  let packages = list.packages.map((name) => ({ name })).filter(wanted);
  checkVersions(packages.map(({ name }) => name));
  const folder = fs.mkdtempSync(join(options.keep ? resolve(options.keep) : tmpdir(), 'packages-'));
  try {
    writeEntries(folder, packages);
    fs.writeFileSync(join(folder, 'packages.json'), JSON.stringify(packages));
    const engine = (name, more) =>
      runEngine({ name, ...more }, Math.max(1, Number(options.jobs)), folder);
    const nodes = [
      await engine('node', {}),
      await engine('node-production', { env: { NODE_ENV: 'production' } }),
    ];
    packages = packages.map(({ name }) => ({
      name,
      kinds: KINDS.filter((kind) => references(nodes, name, kind).length > 0),
    }));
    fs.writeFileSync(join(folder, 'packages.json'), JSON.stringify(packages));
    const results = { other: await engine('other', other), ours: await engine('ours', ours) };
    const loaded = (name) => fs.readFileSync(join(folder, `${name}.loaded`), 'utf8');
    if (loaded('ours') === loaded('other')) throw new Error(`both versions use ${loaded('ours')}`);
    if (options.json) {
      fs.writeFileSync(options.json, JSON.stringify({ packages, nodes, ...results }));
    }
    process.exitCode = report(packages, nodes, results, list) ? 0 : 1;
    console.log(`compared ${loaded('ours')}\nwith     ${loaded('other')}`);
  } finally {
    if (options.keep) console.log(`The outputs are in ${folder}`);
    else fs.rmSync(folder, { recursive: true, force: true });
  }
}

/** Prints the result. Returns whether there is nothing new. */
function report(packages, nodes, { ours, other }, list) {
  const used = new Set();
  const sizes = [];
  const groups = { worse: new Map(), 'wrong in both': new Map() };
  let worse = 0;
  for (const mode of MODES) {
    const count = { builds: 0, right: 0, other: 0, expected: 0 };
    const problems = [];
    for (const { name } of packages) {
      for (const kind of KINDS) {
        if (references(nodes, name, kind).length === 0) continue;
        const now = problem(ours, nodes, name, kind, mode);
        const rule = now && findRule(list.expected, now, name, kind, mode);
        if (rule) {
          used.add(rule);
          count.expected++;
          continue;
        }
        const wrongInOther = problem(other, nodes, name, kind, mode);
        count.builds++;
        if (!wrongInOther) count.other++;
        if (!now) {
          count.right++;
          const [before, after] = [other, ours].map(
            (all) => all[[name, kind, modeName(mode)].join('|')]?.size,
          );
          if (!wrongInOther && before && after) sizes.push({ name, kind, mode, before, after });
          continue;
        }
        if (!wrongInOther) problems.push(`${name}, ${kind}: ${now}`);
        const group = groups[wrongInOther ? 'wrong in both' : 'worse'];
        const key = `${name}: ${now.replace(/\$\d+/g, '')}`;
        const where = group.get(key) ?? group.set(key, new Set()).get(key);
        where.add(`${kind} ${modeName(mode)}`);
      }
    }
    worse += problems.length;
    const known = count.expected ? `, ${count.expected} expected to fail` : '';
    console.log(
      `${problems.length ? 'FAIL' : 'ok  '} ${modeName(mode).padEnd(28)} ${count.right} of ${count.builds} are right, the other version ${count.other}${known}`,
    );
    for (const text of problems.slice(0, 3)) console.log(`       ${text}`);
    if (problems.length > 3) console.log(`       and ${problems.length - 3} more`);
  }
  if (options.details) {
    for (const [title, group] of Object.entries(groups)) {
      if (group.size) console.log(`\n${title}`);
      for (const [key, where] of group) console.log(`  ${key}\n      ${[...where].join(', ')}`);
    }
  }
  const grown = reportSizes(sizes, list.growth, used);
  const unknown = reportSkipped(packages, nodes, list.skipped, used);
  const ran = new Set(packages.map(({ name }) => name));
  const complete = !options.modes;
  const done = [...list.expected, ...list.growth, ...list.skipped].filter(
    (rule) => complete && !used.has(rule) && rule.packages?.some((name) => ran.has(name)),
  );
  for (const { packages: names, reason } of done) {
    console.log(`FAIL "${reason}" (${names}) is right now: remove it from compare-packages.json`);
  }
  return worse === 0 && grown === 0 && unknown === 0 && done.length === 0;
}

/** What Node cannot load has nothing to compare with. Returns how much of it has no known reason. */
function reportSkipped(packages, nodes, known, used) {
  let compared = 0;
  let unknown = 0;
  const lines = [];
  for (const { name } of packages) {
    const without = KINDS.filter((kind) => references(nodes, name, kind).length === 0);
    if (without.length < KINDS.length) compared++;
    for (const kind of without) {
      const rule = findRule(known, '', name, kind, {});
      if (rule) used.add(rule);
      else unknown++;
      const reason = rule?.reason ?? nodes[0][`${name}|${kind}`]?.error ?? 'no result';
      lines.push(`${rule ? 'ok  ' : 'FAIL'} ${name}, ${kind}: not compared, because ${reason}`);
    }
  }
  const builds = packages.length * KINDS.length - lines.length;
  console.log(
    `\nCompared ${compared} of ${packages.length} packages, ${builds * MODES.length} builds for each version`,
  );
  for (const line of lines) console.log(line);
  return unknown;
}

/** Compares the sizes of what is right in both versions. Returns how many forms grew too much. */
function reportSizes(sizes, accepted, used) {
  const limit = parseFloat(options['max-growth']) / 100;
  const add = (map, key, { before, after }) => {
    const sum = map.get(key) ?? map.set(key, { before: 0, after: 0, builds: 0 }).get(key);
    sum.before += before;
    sum.after += after;
    sum.builds++;
  };
  const growth = ({ before, after }) => after / before - 1;
  const percent = (sum) => `${growth(sum) < 0 ? '' : '+'}${(growth(sum) * 100).toFixed(1)}%`;
  const [forms, packages, worst] = [new Map(), new Map(), new Map()];
  for (const size of sizes) {
    const { name, kind, mode } = size;
    const rule = growth(size) > limit && findRule(accepted, '', name, kind, mode);
    if (rule) {
      used.add(rule);
      continue;
    }
    // The platform decides which files of a package are read, not how they are written.
    add(forms, `${kind} ${modeName({ ...mode, platform: undefined })}`, size);
    add(packages, name, size);
    const most = worst.get(name);
    if (!most || size.after - size.before > most.after - most.before) worst.set(name, size);
  }
  const kilobytes = (bytes) => `${(bytes / 1000).toFixed(bytes < 1e5 ? 1 : 0)} kB`;
  const change = (sum) => `${kilobytes(sum.before)} -> ${kilobytes(sum.after)}, ${percent(sum)}`;
  let grown = 0;
  console.log(`\nSize of what is right in both versions, at most +${limit * 100}%`);
  for (const [form, sum] of [...forms].sort(([a], [b]) => a.localeCompare(b))) {
    if (growth(sum) > limit) grown++;
    const state = growth(sum) > limit ? 'FAIL' : 'ok  ';
    console.log(`${state} ${form.padEnd(28)} ${change(sum)} (${sum.builds} builds)`);
  }
  const most = [...packages]
    .filter(([, sum]) => sum.after > sum.before)
    .sort(([, a], [, b]) => b.after - b.before - (a.after - a.before))
    .slice(0, 10);
  if (most.length) console.log('Grew the most:');
  for (const [name, sum] of most) {
    const { kind, mode, ...size } = worst.get(name);
    console.log(`     ${name}: ${change(sum)}; ${kind} ${modeName(mode)} ${change(size)}`);
  }
  return grown;
}

if (options.worker) {
  await work(JSON.parse(options.worker));
  process.exit(0);
} else await main();
