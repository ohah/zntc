#!/usr/bin/env node
// Bundles real packages, runs every output in Node and compares what the package exports with
// Node itself and with a published version. See "실제 패키지 비교" in docs/TESTING.md.
//
//   node scripts/compare-packages.mjs [--only react,axios] [--modes browser+esm,node+cjs] [--jobs 3]
//     [--kinds static,dynamic,require,named]
//     [--core packages/core] [--addon <file>] [--max-growth 2%] [--details] [--keep <dir>]
//     [--packages <folder with package.json and node_modules>]
//     [--behaviour]      runs small programs and compares what they print, see behaviour.mjs.
//                        Without --packages it takes what is installed for this repository.
//                        --only takes a part of a program's name, e.g. --only moment
//     [--bundlers <folder with node_modules>]     also builds with those of esbuild, Rolldown, Rspack
//                                                and Bun that are in it, and prints a table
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
import { gzipSync } from 'node:zlib';
import {
  entryOf,
  idOf,
  openPackages,
  reportBehaviour,
  reportBehaviourOfAll,
  runProgram,
  writePrograms,
} from './compare-packages/behaviour.mjs';
import {
  BUNDLERS,
  entryName,
  installedBundlers,
  isRefusal,
  openBundler,
  programOf,
} from './compare-packages/bundlers.mjs';
import {
  allModes,
  checkVersions,
  chooseNames,
  entryFile,
  findRule,
  firstLine,
  groupOf,
  inputs,
  isBuilt,
  KINDS,
  kindsOf,
  modeName,
  openUndeclared,
  packageOf,
  problem,
  references,
  run,
  writeEntries,
  writeNamedEntries,
} from './compare-packages/check.mjs';

const root = resolve(import.meta.dirname, '..');
const { values: options } = parseArgs({
  options: {
    only: { type: 'string' },
    modes: { type: 'string' },
    kinds: { type: 'string', default: KINDS.join(',') },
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
    bundlers: { type: 'string' },
    packages: { type: 'string' },
    behaviour: { type: 'boolean', default: false },
    // One share of the packages for one version, in a process of its own.
    worker: { type: 'string' },
  },
});
const installed = options.packages ?? join(import.meta.dirname, 'compare-packages');
const MODES = allModes().filter(
  (mode) => options.modes?.split(',').includes(modeName(mode)) ?? true,
);

// ---------------------------------------------------------------------------------------------
// One engine: this file again, once for each job. A crash of the compiler ends such a process; the
// next one goes on behind the build that caused it.

function runEngine(engine, jobs, work) {
  const shards = Array.from({ length: jobs }, async (_, shard) => {
    const log = join(work, `${engine.name}.${shard}.jsonl`);
    const job = JSON.stringify({ ...engine, work, shard, jobs, log, node: process.execPath });
    const args = [import.meta.filename, '--worker', job, '--packages', installed];
    if (options.behaviour) args.push('--behaviour');
    const program = engine.bundlers ? programOf(engine.name, engine.bundlers) : process.execPath;
    if (options.modes) args.push('--modes', options.modes);
    if (options.keep) args.push('--keep', options.keep);
    for (let done = false, last; !done; ) {
      const child = spawn(program, args, {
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

async function work(job) {
  const { name: engine, core: from, addon, bundlers, node, work: folder, shard, jobs, log } = job;
  const packages = JSON.parse(fs.readFileSync(join(folder, 'packages.json'), 'utf8'));
  if (!fs.existsSync(log)) fs.writeFileSync(log, '');
  const lines = fs.readFileSync(log, 'utf8').split('\n').filter(Boolean);
  const known = new Set(lines.map((line) => JSON.parse(line)[0]));
  const put = (id, result) => fs.appendFileSync(log, `${JSON.stringify([id, result])}\n`);
  let build = bundlers && (await openBundler(engine, bundlers));
  if (from) {
    const core = await import(pathToFileURL(join(from, 'dist/index.js')).href);
    build = (...args) => buildOurs(core, ...args);
    core.init(addon);
    const loaded = process.report
      .getReport()
      .sharedObjects.filter((path) => path.endsWith('.node'));
    fs.writeFileSync(join(folder, `${engine}.loaded`), loaded.join());
  }

  if (options.behaviour) return workOnPrograms(job, build, packages, known, put);

  const undeclared = build && openUndeclared(installed);

  const running = new Set();
  const later = async (id, { main, ...more }, cwd, then) => {
    while (running.size >= 3) await Promise.race(running);
    const task = run(main, cwd, folder, node).then((result) => {
      put(id, { ...result, ...more });
      then?.();
    });
    running.add(task);
    task.finally(() => running.delete(task));
  };
  for (let index = shard; index < packages.length; index += jobs) {
    const { name, kinds } = packages[index];
    for (const mode of build ? MODES : [{ format: 'esm' }]) {
      for (const kind of kinds) {
        const id = build ? [name, kind, modeName(mode)].join('|') : [name, kind].join('|');
        const file = entryFile(index, packages[index], kind, mode.format);
        const entry = join(inputs(folder), file);
        if (known.has(id) || (build && !isBuilt(kind, mode))) continue;
        if (!build) {
          await later(id, { main: entry }, folder);
          continue;
        }
        fs.writeFileSync(`${log}.now`, id);
        const parts = [engine, name.replaceAll('/', '_'), file, modeName(mode)];
        const out = join(folder, 'out', parts.join('-'));
        fs.mkdirSync(out, { recursive: true });
        const failure = await build(entry, out, mode, inputs(folder));
        const output = failure.build ? failure : outputOf(entry, out, mode, undeclared);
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

async function workOnPrograms(job, build, programs, known, put) {
  const { name: engine, node, work: folder, shard, jobs, log } = job;
  const { jsdom } = JSON.parse(fs.readFileSync(join(folder, 'environment.json'), 'utf8'));
  for (let index = shard; index < programs.length; index += jobs) {
    const program = programs[index];
    const dom = program.dom && jsdom;
    const forms =
      engine === 'ours' && program.configured
        ? [...program.forms, program.configured]
        : program.forms;
    for (const mode of build ? forms : [undefined]) {
      const configured = mode && mode === program.configured;
      const id = idOf(program.name, mode, configured);
      const entry = entryOf(program, mode);
      if (known.has(id) || program.missing.length) continue;
      if (!build) {
        put(id, await runProgram(folder, entry, mode, dom, node));
        continue;
      }
      fs.writeFileSync(`${log}.now`, id);
      const form = modeName(mode) + (configured ? '+configured' : '');
      const out = join(folder, 'out', [engine, program.index, form].join('-'));
      fs.mkdirSync(out, { recursive: true });
      const failure = await build(entry, out, mode, program.dir);
      const output = failure.build ? failure : outputOf(entry, out, mode, () => []);
      if (output.build) put(id, output);
      else
        put(id, { ...(await runProgram(folder, output.main, mode, dom, node)), size: output.size });
      if (!options.keep) fs.rmSync(out, { recursive: true, force: true });
    }
  }
}

function buildOurs(core, entry, outdir, mode) {
  let result;
  try {
    result = core.buildSync({ entryPoints: [entry], outdir, write: false, ...mode });
  } catch (error) {
    return { build: firstLine(error.message) };
  }
  if (result.errors?.length)
    return { build: firstLine(result.errors[0].text ?? result.errors[0].message) };
  for (const file of result.outputFiles) {
    const path = resolve(outdir, file.path);
    fs.mkdirSync(dirname(path), { recursive: true });
    fs.writeFileSync(path, file.contents);
  }
  return {};
}

/** The script to run, the size of all scripts, and the names in them that nothing declares. */
function outputOf(entry, outdir, mode, undeclared) {
  const scripts = fs
    .readdirSync(outdir, { recursive: true })
    .filter((path) => /\.[cm]?js$/.test(path));
  const main = scripts.find((path) => [`${entryName(entry)}.js`, 'bundle.js'].includes(path));
  if (!main) return { build: 'no output for the entry' };
  const sourceType = mode.format === 'esm' ? 'module' : 'script';
  const names = new Set();
  let size = 0;
  // Two letters instead of one for a name count for much less there.
  let gzip = 0;
  for (const path of scripts) {
    const text = fs.readFileSync(join(outdir, path), 'utf8');
    size += Buffer.byteLength(text);
    if (mode.minify) gzip += gzipSync(text, { level: 9 }).length;
    try {
      for (const name of undeclared(text, sourceType)) names.add(name);
    } catch {
      // It does not run either, and Node says why.
    }
  }
  const type = mode.format === 'esm' ? 'module' : 'commonjs';
  fs.writeFileSync(join(outdir, 'package.json'), JSON.stringify({ type }));
  return { main: join(outdir, main), size, gzip, undeclared: [...names] };
}

/** This version and the one to compare it with. */
function chooseVersions() {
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
  return { ours, other };
}

function checkEngines(folder) {
  const loaded = (name) => fs.readFileSync(join(folder, `${name}.loaded`), 'utf8');
  if (loaded('ours') === loaded('other')) throw new Error(`both versions use ${loaded('ours')}`);
  return `compared ${loaded('ours')}\nwith     ${loaded('other')}`;
}

async function compareBehaviour(list) {
  if (options.from) {
    const { all, ...results } = JSON.parse(fs.readFileSync(options.from, 'utf8'));
    const good = reportBehaviour(all, results, list, options.details);
    reportBehaviourOfAll(all, results);
    process.exit(good ? 0 : 1);
  }
  const { ours, other } = chooseVersions();
  const bundlers = options.bundlers ? installedBundlers(options.bundlers) : {};
  const folder = fs.mkdtempSync(join(options.keep ? resolve(options.keep) : tmpdir(), 'programs-'));
  try {
    const find = openPackages(options.packages, root);
    const all = writePrograms(folder, find, options.only?.split(','), list.expected);
    const [[, jsdom]] = openPackages(undefined, root)(['jsdom']);
    fs.writeFileSync(join(folder, 'packages.json'), JSON.stringify(all));
    fs.writeFileSync(join(folder, 'environment.json'), JSON.stringify({ jsdom }));
    const engine = (name, more) =>
      runEngine({ name, ...more }, Math.max(1, Number(options.jobs)), folder);
    const results = { node: await engine('node', {}) };
    results.other = await engine('other', other);
    results.ours = await engine('ours', ours);
    const engines = checkEngines(folder);
    for (const name of Object.keys(bundlers))
      results[name] = await engine(name, { bundlers: options.bundlers });
    results.bundlers = bundlers;
    if (options.json) fs.writeFileSync(options.json, JSON.stringify({ all, ...results }));
    process.exitCode = reportBehaviour(all, results, list, options.details) ? 0 : 1;
    reportBehaviourOfAll(all, results);
    console.log(engines);
  } finally {
    if (options.keep) console.log(`The outputs are in ${folder}`);
    else fs.rmSync(folder, { recursive: true, force: true });
  }
}

async function main() {
  const wantedKinds = options.kinds.split(',');
  const unknownKind = wantedKinds.find((kind) => !KINDS.includes(kind));
  if (unknownKind) throw new Error(`no kind "${unknownKind}", there are ${KINDS.join(', ')}`);
  const unknown = options.modes
    ?.split(',')
    .find((name) => !allModes().some((mode) => modeName(mode) === name));
  if (unknown) {
    throw new Error(`no mode "${unknown}", there are ${allModes().map(modeName).join(', ')}`);
  }
  const list = JSON.parse(
    fs.readFileSync(join(import.meta.dirname, 'compare-packages.json'), 'utf8'),
  );
  if (options.behaviour) return compareBehaviour(list.behaviour);
  const only = options.only?.split(',');
  const wanted = ({ name }) => !only || only.includes(name);
  const missingName = only?.find((name) => !list.packages.includes(name));
  if (missingName) throw new Error(`${missingName} is not in compare-packages.json`);
  if (options.from) {
    const { packages, nodes, ...results } = JSON.parse(fs.readFileSync(options.from, 'utf8'));
    const good = report(packages.filter(wanted), nodes, results, list);
    reportBundlers(packages.filter(wanted), nodes, results, list);
    process.exit(good ? 0 : 1);
  }
  const { ours, other } = chooseVersions();
  const bundlers = options.bundlers ? installedBundlers(options.bundlers) : {};
  const names = list.packages.filter((name) => wanted({ name }));
  const versions = checkVersions(names, installed);
  let packages = names.map((name) => ({ name, version: versions[packageOf(name)] }));
  const save = (kinds) => {
    packages = packages.map((entry) => ({ ...entry, kinds: kindsOf(entry).filter(kinds(entry)) }));
    fs.writeFileSync(join(folder, 'packages.json'), JSON.stringify(packages));
  };
  const folder = fs.mkdtempSync(join(options.keep ? resolve(options.keep) : tmpdir(), 'packages-'));
  try {
    writeEntries(folder, packages, installed);
    const engine = (name, more) =>
      runEngine({ name, ...more }, Math.max(1, Number(options.jobs)), folder);
    // What the first run has shown is not repeated in the second one.
    const runNode = async () => [
      await engine('node', {}),
      await engine('node-production', { env: { NODE_ENV: 'production' } }),
    ];
    save(() => () => true);
    let nodes = await runNode();
    if (wantedKinds.includes('named')) {
      packages = packages.map((entry) => {
        const [reference] = references(nodes, entry.name, 'static');
        return { ...entry, named: chooseNames(reference, list.named) };
      });
      writeNamedEntries(folder, packages);
      save(() => () => true);
      nodes = await runNode();
    }
    save(
      ({ name }) =>
        (kind) =>
          wantedKinds.includes(groupOf(kind)) && references(nodes, name, kind).length > 0,
    );
    const results = { other: await engine('other', other), ours: await engine('ours', ours) };
    const engines = checkEngines(folder);
    for (const name of Object.keys(bundlers))
      results[name] = await engine(name, { bundlers: options.bundlers });
    results.bundlers = bundlers;
    if (options.json) {
      fs.writeFileSync(options.json, JSON.stringify({ packages, nodes, ...results }));
    }
    process.exitCode = report(packages, nodes, results, list) ? 0 : 1;
    reportBundlers(packages, nodes, results, list);
    console.log(engines);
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
    if (!packages.some(({ kinds }) => kinds.some((kind) => isBuilt(kind, mode)))) continue;
    for (const { name, kinds } of packages) {
      for (const kind of kinds) {
        if (!isBuilt(kind, mode)) continue;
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
        const single = groupOf(kind) === 'named' ? ` { ${kind.slice(6)} }` : '';
        const key = `${name}${single}: ${now.replace(/\$\d+/g, '')}`;
        const where = group.get(key) ?? group.set(key, new Set()).get(key);
        where.add(`${groupOf(kind)} ${modeName(mode)}`);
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
  const complete = !options.modes && options.kinds === KINDS.join(',');
  const done = [...list.expected, ...list.growth, ...list.skipped].filter(
    (rule) => complete && !used.has(rule) && rule.packages?.some((name) => ran.has(name)),
  );
  for (const { packages: names, reason } of done) {
    console.log(`FAIL "${reason}" (${names}) is right now: remove it from compare-packages.json`);
  }
  return worse === 0 && grown === 0 && unknown === 0 && done.length === 0;
}

/** How often this version and the other bundlers are right. It decides nothing about the exit code. */
function reportBundlers(packages, nodes, { ours, bundlers = {}, ...others }, list) {
  const results = { ZNTC: ours };
  for (const name of Object.keys(BUNDLERS)) if (bundlers[name]) results[name] = others[name];
  const tools = Object.keys(results);
  if (tools.length === 1) return;
  const rows = [];
  for (const { name, kinds } of packages) {
    for (const kind of kinds) {
      for (const mode of MODES.filter((one) => isBuilt(kind, one))) {
        const row = { name, kind, mode, state: {}, text: {} };
        for (const tool of tools) {
          const result = results[tool][[name, kind, modeName(mode)].join('|')];
          const text = problem(results[tool], nodes, name, kind, mode, false);
          row.text[tool] = text;
          if (!text) row.state[tool] = 'right';
          else if (isRefusal(result?.build ?? '')) row.state[tool] = 'refused';
          else if (findRule(list.expected, text, name, kind, mode)) row.state[tool] = 'impossible';
          else row.state[tool] = 'wrong';
        }
        // What nobody gets right says something about the package.
        const fails = (tool) => ['wrong', 'impossible'].includes(row.state[tool]);
        if (tools.every(fails)) for (const tool of tools) row.state[tool] = 'impossible';
        rows.push(row);
      }
    }
  }
  const count = (some, tool, state) => some.filter((row) => row.state[tool] === state).length;
  const parts = [
    ['all but ES5', ({ mode }) => !mode.target],
    ['whole package', ({ mode, kind }) => !mode.target && groupOf(kind) !== 'named'],
    ['single name', ({ mode, kind }) => !mode.target && groupOf(kind) === 'named'],
    ['minified', ({ mode }) => mode.minify],
    ['ES5', ({ mode }) => mode.target],
  ];
  const versions = tools.map((tool) => (bundlers[tool] ? `${tool} ${bundlers[tool]}` : tool));
  console.log('\nright / refused with a clear message / impossible or right in nobody / wrong\n');
  console.log(
    `| | builds | ${versions.join(' | ')} |\n| --- | --: |${' --: |'.repeat(tools.length)}`,
  );
  for (const [title, belongs] of parts) {
    const some = rows.filter(belongs);
    if (some.length === 0) continue;
    const cells = tools.map((tool) => {
      const [right, ...rest] = ['right', 'refused', 'impossible', 'wrong'].map((state) =>
        count(some, tool, state),
      );
      return `${right} (${((100 * right) / some.length).toFixed(1)}%) / ${rest.join(' / ')}`;
    });
    console.log(`| ${title} | ${some.length} | ${cells.join(' | ')} |`);
  }
  // Unused functions stay in what is not minified. What they use may be missing.
  const lost = tools.map((tool) => {
    const some = rows.filter(({ name, kind, mode }) => {
      const result = results[tool][[name, kind, modeName(mode)].join('|')];
      return mode.minify && result?.undeclared?.length > 0;
    });
    return some.length;
  });
  console.log(`| minified, uses names that nothing declares | | ${lost.join(' | ')} |`);
  reportSizesOfAll(rows, results, versions);
  for (const tool of tools) {
    const groups = new Map();
    for (const row of rows) {
      if (row.state[tool] !== 'wrong') continue;
      const right = tools.filter((one) => row.state[one] === 'right');
      if (right.length < 2) continue;
      const key = `${row.name}, ${row.kind}: ${row.text[tool]}`;
      groups.set(key, (groups.get(key) ?? 0) + 1);
    }
    console.log(`\nWrong in ${tool}, right in at least two others: ${groups.size || 'nothing'}`);
    const lines = [...groups].sort((a, b) => b[1] - a[1]);
    for (const [text, builds] of options.details ? lines : lines.slice(0, 20))
      console.log(`  ${text} (${builds} builds)`);
    if (!options.details && lines.length > 20) console.log(`  and ${lines.length - 20} more`);
  }
}

/** The sizes of what all of them get right, minified, as ES modules for browsers. */
function reportSizesOfAll(rows, results, versions) {
  const tools = Object.keys(results);
  const belongs = ({ mode, state }) =>
    modeName(mode) === 'browser+esm+minify' && tools.every((tool) => state[tool] === 'right');
  const sizeOf = (some, tool, key) =>
    some.reduce((sum, { name, kind, mode }) => {
      return sum + results[tool][[name, kind, modeName(mode)].join('|')][key];
    }, 0);
  const kilobytes = (bytes) => Math.round(bytes / 1000).toLocaleString('en');
  console.log('\nkB of what all get right, minified ES modules for browsers\n');
  console.log(
    `| | builds | ${versions.join(' | ')} |\n| --- | --: |${' --: |'.repeat(tools.length)}`,
  );
  const groups = {
    'whole package': (row) => groupOf(row.kind) !== 'named',
    'single name': (row) => groupOf(row.kind) === 'named',
  };
  for (const [title, isIn] of Object.entries(groups)) {
    const some = rows.filter((row) => belongs(row) && isIn(row));
    if (some.length === 0) continue;
    for (const key of ['size', 'gzip']) {
      const cells = tools.map((tool) => kilobytes(sizeOf(some, tool, key)));
      console.log(
        `| ${title}${key === 'gzip' ? ', gzip' : ''} | ${some.length} | ${cells.join(' | ')} |`,
      );
    }
  }
  const packages = Map.groupBy(rows.filter(belongs), ({ name }) => name);
  const larger = [...packages].map(([name, some]) => {
    const sizes = tools.map((tool) => sizeOf(some, tool, 'gzip'));
    return { name, sizes, more: sizes[0] - Math.min(...sizes) };
  });
  larger.sort((a, b) => b.more - a.more);
  console.log('\nZNTC is larger than the smallest, gzip, kB:');
  for (const { name, sizes, more } of larger.slice(0, options.details ? 40 : 12)) {
    const all = tools.map((tool, index) => `${tool} ${kilobytes(sizes[index])}`);
    console.log(`  ${name}: +${kilobytes(more)} (${all.join(', ')})`);
  }
}

/** What Node cannot load has nothing to compare with. Returns how much of it has no known reason. */
function reportSkipped(packages, nodes, known, used) {
  let compared = 0;
  let unknown = 0;
  const lines = [];
  let builds = 0;
  for (const { name, named, kinds } of packages) {
    if (kinds.length > 0) compared++;
    for (const kind of kinds) builds += MODES.filter((mode) => isBuilt(kind, mode)).length;
    const without = kindsOf({ named }).filter(
      (kind) =>
        options.kinds.split(',').includes(groupOf(kind)) &&
        references(nodes, name, kind).length === 0,
    );
    for (const kind of without) {
      const rule = findRule(known, '', name, kind, {});
      if (rule) used.add(rule);
      else unknown++;
      const reason = rule?.reason ?? nodes[0][`${name}|${kind}`]?.error ?? 'no result';
      lines.push(`${rule ? 'ok  ' : 'FAIL'} ${name}, ${kind}: not compared, because ${reason}`);
    }
  }
  console.log(
    `\nCompared ${compared} of ${packages.length} packages, ${builds} builds for each version`,
  );
  for (const line of lines) console.log(line);
  const versions = packages.map(({ name, version }) => `${packageOf(name)} ${version}`);
  console.log(`Versions: ${[...new Set(versions)].join(', ')}`);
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
    add(forms, `${groupOf(kind)} ${modeName({ ...mode, platform: undefined })}`, size);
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
