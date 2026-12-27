// scripts/compare-packages.mjs --behaviour: runs the programs of programs.md in Node, bundles each of
// them in a few forms, runs the outputs and compares what they print. The names of the exports say
// nothing about a locale that nobody registered.

import { spawn } from 'node:child_process';
import * as fs from 'node:fs';
import { builtinModules, createRequire } from 'node:module';
import { dirname, join, relative, resolve } from 'node:path';
import { findRule, firstLine, modeName, packageOf } from './check.mjs';
import { BUNDLERS, isRefusal } from './bundlers.mjs';

/** The code blocks of programs.md: { name, code, node, document, native }. */
export function readPrograms(
  text = fs.readFileSync(join(import.meta.dirname, 'programs.md'), 'utf8'),
) {
  const blocks = text.matchAll(/^### (.+?)(?: \(([^)]*)\))?\n+```js\n([^]*?)^```$/gm);
  return [...blocks].map(([, name, words = '', code]) => {
    const has = (word) => words.split(', ').includes(word);
    return { name, code, node: has('node'), document: has('document'), native: !has('no native') };
  });
}

/** With `splitting` the program is behind import(). */
const FORMS = [
  { platform: 'browser', format: 'esm' },
  { platform: 'browser', format: 'esm', minify: true },
  { platform: 'browser', format: 'esm', splitting: true, minify: true },
  { platform: 'browser', format: 'cjs', minify: true },
  { platform: 'browser', format: 'iife', minify: true, target: 'es5' },
  { platform: 'node', format: 'esm' },
  { platform: 'node', format: 'cjs' },
  { platform: 'react-native', format: 'iife', minify: true },
];

/** A program for Node has no other form. What a browser would need of it does not exist. */
export function formsOf({ node, native }) {
  if (!node) return FORMS.filter((form) => native || form.platform !== 'react-native');
  const forms = FORMS.filter((form) => form.format !== 'iife');
  const all = forms.map((form) => ({ ...form, platform: 'node' }));
  return all.filter((form, at) => all.findIndex((one) => modeName(one) === modeName(form)) === at);
}

const IMPORT = /(?:\bfrom|\bimport|\bimport\(|\brequire\()\s*'([^'.][^']*)'/g;
const packagesOf = (code) => {
  const paths = [...code.matchAll(IMPORT)].map(([, path]) => path);
  const others = paths.filter(
    (path) => !path.startsWith('node:') && !builtinModules.includes(path),
  );
  return [...new Set(others.map(packageOf))];
};

/** Finds packages in a folder with node_modules, or in what Bun installed for this repository. */
export function openPackages(folder, root) {
  if (folder) {
    return (names) =>
      names.map((name) => {
        const dir = join(resolve(folder), 'node_modules', name);
        return [name, fs.existsSync(dir) ? fs.realpathSync(dir) : null];
      });
  }
  const store = fs.realpathSync(join(root, 'node_modules/.bun'));
  const versions = Map.groupBy(fs.readdirSync(store), (dir) => dir.slice(0, dir.indexOf('@', 1)));
  const numbers = (dir) =>
    dir
      .slice(dir.indexOf('@', 1) + 1)
      .split(/[+-]/)[0]
      .split('.')
      .map(Number);
  const newer = (a, b) => {
    const [x, y] = [numbers(a), numbers(b)];
    return y[0] - x[0] || y[1] - x[1] || y[2] - x[2] || a.localeCompare(b, 'en');
  };
  const placesOf = (name) =>
    (versions.get(name.replace('/', '+')) ?? [])
      .sort(newer)
      .map((dir) => join(store, dir, 'node_modules', name))
      .filter(fs.existsSync);
  /** What a package gets when it imports another one. */
  const seenFrom = (name, place, other) => {
    const own = join(place.slice(0, -name.length), other);
    return fs.existsSync(own) ? fs.realpathSync(own) : null;
  };
  // Two packages of a program that use each other have to be the ones that belong together.
  const fits = (chosen, name, place) =>
    chosen.every(([other, there]) => {
      return (
        (seenFrom(name, place, other) ?? there) === there &&
        (seenFrom(other, there, name) ?? place) === place
      );
    });
  const choose = (names, chosen = []) => {
    if (names.length === 0) return chosen;
    const [name, ...rest] = names;
    for (const place of placesOf(name)) {
      const all = fits(chosen, name, place) && choose(rest, [...chosen, [name, place]]);
      if (all) return all;
    }
    return null;
  };

  // React DOM refuses a React of another version, and React Native decides which one is installed for
  // the libraries. Those get a copy that finds the React of the program.
  const isReact = (name) => name === 'react' || name === 'react-dom';
  const versionOf = (place) =>
    place && JSON.parse(fs.readFileSync(join(place, 'package.json'), 'utf8')).version;
  const dom = placesOf('react-dom').find(
    (place) => versionOf(place) === versionOf(seenFrom('react-dom', place, 'react')),
  );
  const react = { 'react-dom': dom, react: dom && seenFrom('react-dom', dom, 'react') };
  /** Without React Native: an optional peer of a few libraries, with hundreds of packages. */
  const usedBy = (name, place) => {
    const folder = place.slice(0, -name.length);
    const names = fs
      .globSync(['[!.@]*', '@*/*'], { cwd: folder })
      .filter(
        (other) => other !== name && other !== 'react-native' && fs.existsSync(join(folder, other)),
      );
    return names.map((other) => [other, fs.realpathSync(join(folder, other))]);
  };
  const findsOther = (name, place, seen = new Set()) => {
    if (seen.has(place)) return false;
    seen.add(place);
    return usedBy(name, place).some(([other, there]) =>
      isReact(other) ? there !== react[other] : findsOther(other, there, seen),
    );
  };
  const copies = new Map();
  const copy = (name, place, work) => {
    if (copies.has(place)) return copies.get(place);
    const target = join(work, 'packages', relative(store, place));
    copies.set(place, target);
    fs.cpSync(place, target, { recursive: true, mode: fs.constants.COPYFILE_FICLONE });
    const siblings = target.slice(0, -name.length);
    for (const [other, there] of usedBy(name, place))
      if (!isReact(other)) link(copy(other, there, work), join(siblings, other));
    for (const [other, there] of Object.entries(react)) link(there, join(siblings, other));
    return target;
  };

  return (names, work) => {
    const others = names.filter((name) => !isReact(name));
    const places = choose(others) ?? others.map((name) => [name, placesOf(name)[0] ?? null]);
    if (dom)
      for (const [name, place] of places)
        if (place && findsOther(name, place)) copy(name, place, work);
    return [
      ...names.filter(isReact).map((name) => [name, react[name]]),
      ...places.map(([name, place]) => [name, copies.get(place) ?? place]),
    ];
  };
}

function link(place, target) {
  fs.mkdirSync(dirname(target), { recursive: true });
  fs.symlinkSync(place, target);
}

/** Runs a file where the script does not see the names that Node gives to a CommonJS file. */
const RUN = `
const { readFileSync } = require('node:fs');
const { runInThisContext } = require('node:vm');
const { pathToFileURL } = require('node:url');
const { file, script, node, jsdom } = JSON.parse(process.argv[2]);
// Node itself would print the line first. That is the whole bundle when it is minified.
process.on('uncaughtException', (error) => {
  console.error(String(error));
  process.exit(1);
});
if (!node) globalThis.self = globalThis;
if (jsdom) {
  const { JSDOM } = require(jsdom);
  const { window } = new JSDOM('<!doctype html><div id="root"></div>', { url: 'http://localhost/', pretendToBeVisual: true });
  for (const name of Object.getOwnPropertyNames(window)) {
    if (name in globalThis && !/^(navigator|Event|EventTarget|CustomEvent|MessageEvent|DOMException)$/.test(name)) continue;
    Object.defineProperty(globalThis, name, { configurable: true, writable: true, value: window[name] });
  }
  for (const name of ['addEventListener', 'removeEventListener', 'dispatchEvent'])
    globalThis[name] = window[name].bind(window);
  globalThis.window = globalThis.self = globalThis;
}
// An open port keeps Node running, and React never closes its own.
let quiet = 0;
setInterval(() => {
  quiet = process.getActiveResourcesInfo().every((name) => /MessagePort|Pipe|TTY/.test(name)) ? quiet + 1 : 0;
  if (quiet > 5) process.exit();
}, 20).unref();
if (script) runInThisContext(readFileSync(file, 'utf8'), { filename: file });
else import(pathToFileURL(file).href);
`;

const nameOfFile = (index) => `${index}.program`;

// Exercise the documented settings on the same program, in addition to its default forms.
// Resolve a transitive dependency from the package that owns it. For a direct import keep
// the original specifier so the bundler picks its import condition, not Node's require one.
function configuredNativeForm(dir, forms, { importFirst, from, alias, conditions }) {
  const mode = forms.find((form) => form.platform === 'react-native');
  if (!mode) throw new Error(`no React Native form in ${dir}`);
  const app = createRequire(join(dir, 'package.json'));
  const owner = from && createRequire(app.resolve(from));
  if (alias) return { ...mode, alias: { [alias]: owner.resolve(alias) } };
  if (importFirst) {
    const path = owner ? owner.resolve(importFirst) : importFirst;
    const before = join(dir, 'before.mjs');
    fs.writeFileSync(before, `import ${JSON.stringify(path)};\n`);
    return { ...mode, runBeforeMain: [before] };
  }
  return { ...mode, conditions };
}

/** Writes the programs. Returns them with their forms, or with the packages that are missing. */
export function writePrograms(folder, find, only, expected = []) {
  fs.writeFileSync(join(folder, 'run.cjs'), RUN);
  const chosen = readPrograms().filter(
    ({ name }) => !only || only.some((text) => name.includes(text)),
  );
  if (chosen.length === 0) throw new Error(`no program has ${only.join(' or ')} in its name`);
  return chosen.map((program, index) => {
    const { name } = program;
    const dir = join(folder, 'in', String(index));
    const places = find(packagesOf(program.code), folder);
    const missing = places.filter(([, place]) => !place).map(([one]) => one);
    fs.mkdirSync(join(dir, 'node_modules'), { recursive: true });
    for (const [one, place] of places) if (place) link(place, join(dir, 'node_modules', one));
    fs.writeFileSync(join(dir, 'package.json'), '{}');
    fs.writeFileSync(join(dir, `${nameOfFile(index)}.mjs`), program.code);
    fs.writeFileSync(join(dir, `${index}.lazy.mjs`), `import('./${nameOfFile(index)}.mjs');\n`);
    const versions = places
      .filter(([, place]) => place)
      .map(([one, place]) => {
        return `${one} ${JSON.parse(fs.readFileSync(join(place, 'package.json'), 'utf8')).version}`;
      });
    const forms = formsOf(program);
    const rule = expected.find((one) => one.verify && one.packages.includes(name));
    const configured =
      rule && !missing.length ? configuredNativeForm(dir, forms, rule.verify) : undefined;
    return { name, index, dir, missing, versions, dom: program.document, forms, configured };
  });
}

export const entryOf = ({ index, dir }, mode) =>
  join(dir, mode?.splitting ? `${index}.lazy.mjs` : `${nameOfFile(index)}.mjs`);

export function runProgram(folder, file, mode, dom, node = process.execPath) {
  const script = mode?.format === 'iife';
  const job = { file, script, node: !mode || mode.platform === 'node', jsdom: dom };
  const args = ['--no-warnings', join(folder, 'run.cjs'), JSON.stringify(job)];
  return new Promise((done) => {
    const child = spawn(node, args, {
      cwd: folder,
      env: { ...process.env, TZ: 'UTC', LANG: 'en_US.UTF-8' },
    });
    let stdout = '';
    let stderr = '';
    const timer = setTimeout(() => child.kill('SIGKILL'), 60_000);
    child.stdout.on('data', (data) => (stdout += data));
    child.stderr.on('data', (data) => (stderr += data));
    child.on('close', (code) => {
      clearTimeout(timer);
      const error = stderr.split('\n').find((line) => /^\S*(Error|Exception)\b/.test(line));
      if (code !== 0) done({ error: firstLine(error ?? stderr.trim()) || `exit code ${code}` });
      else done({ output: stdout.trim() });
    });
  });
}

const idOf = (name, mode, configured = false) =>
  mode ? `${name}|${modeName(mode)}${configured ? '+configured' : ''}` : name;
export { idOf };

function problemOf(results, node, name, mode, configured = false) {
  const result = results[idOf(name, mode, configured)];
  if (!result) return 'no result';
  if (result.build) return `does not build: ${result.build}`;
  if (result.error) return `does not run: ${result.error}`;
  if (result.output === node.output) return null;
  const [got, wanted] = [result.output, node.output].map((text) => text.split('\n'));
  const line = wanted.findIndex((text, at) => text !== got[at]);
  const at = line < 0 ? wanted.length : line;
  return `prints ${JSON.stringify(got[at] ?? 'nothing').slice(0, 120)}, not ${JSON.stringify(wanted[at] ?? 'nothing').slice(0, 120)}`;
}

/** Prints the result. Returns whether there is nothing new. */
export function reportBehaviour(all, { node, ours, other }, list, details) {
  const used = new Map();
  const compared = all.filter(({ name }) => node[name]?.output);
  const forms = [...new Map(all.flatMap((one) => one.forms).map((form) => [modeName(form), form]))];
  let good = true;
  const both = new Map();
  for (const [form, mode] of forms) {
    const count = { all: 0, right: 0, other: 0, expected: 0 };
    const worse = [];
    for (const { name, forms: own } of compared) {
      if (!own.some((one) => modeName(one) === form)) continue;
      const now = problemOf(ours, node[name], name, mode);
      const rule = now && findRule(list.expected, now, name, 'program', mode);
      if (rule) {
        if (!used.has(rule)) used.set(rule, new Set());
        used.get(rule).add(name);
        count.expected++;
        continue;
      }
      const before = problemOf(other, node[name], name, mode);
      count.all++;
      if (!before) count.other++;
      if (!now) count.right++;
      else if (!before) worse.push(`${name}: ${now}`);
      else {
        const key = `${name}: ${now}`;
        both.set(key, [...(both.get(key) ?? []), form]);
      }
    }
    if (worse.length) good = false;
    const known = count.expected ? `, ${count.expected} expected to fail` : '';
    console.log(
      `${worse.length ? 'FAIL' : 'ok  '} ${form.padEnd(28)} ${count.right} of ${count.all} are right, the other version ${count.other}${known}`,
    );
    for (const text of worse) console.log(`       ${text}`);
  }
  if (both.size) console.log(`\nWrong in both versions: ${both.size}`);
  if (details)
    for (const [text, where] of both) console.log(`  ${text}\n      ${where.join(', ')}`);
  const builds = compared.reduce((sum, { forms: own }) => sum + own.length, 0);
  console.log(
    `\nCompared ${compared.length} of ${all.length} programs, ${builds} builds for each version`,
  );
  for (const { name, missing } of all) {
    if (node[name]?.output) continue;
    const reason = missing.length
      ? `${missing.join(', ')} is not installed`
      : (node[name]?.error ?? 'Node prints nothing');
    console.log(`FAIL ${name}: not compared, because ${reason}`);
    good = false;
  }
  const ran = new Set(all.map(({ name }) => name));
  for (const rule of list.expected) {
    for (const name of rule.packages ?? []) {
      if (!ran.has(name) || used.get(rule)?.has(name)) continue;
      console.log(`FAIL ${name} no longer matches "${rule.reason}". Check compare-packages.json`);
      good = false;
    }
  }
  // These are checks of the current version only. Keep them out of the bundler comparison.
  for (const { name, configured } of compared) {
    if (!configured) continue;
    const problem = problemOf(ours, node[name], name, configured, true);
    console.log(
      `${problem ? 'FAIL' : 'ok  '} configured React Native: ${name}${problem ? ': ' + problem : ''}`,
    );
    if (problem) good = false;
  }
  if (details)
    console.log(
      `Versions: ${[...new Set(all.flatMap(({ versions }) => versions))].sort().join(', ')}`,
    );
  return good;
}

/** How often ZNTC and the other bundlers are right. It decides nothing about the exit code. */
export function reportBehaviourOfAll(all, { node, ours, bundlers = {}, ...others }) {
  const results = { ZNTC: ours };
  for (const name of Object.keys(BUNDLERS)) if (bundlers[name]) results[name] = others[name];
  const tools = Object.keys(results);
  if (tools.length === 1) return;
  const rows = [];
  for (const { name, forms } of all) {
    if (!node[name]?.output) continue;
    for (const mode of forms) {
      const row = { name, form: modeName(mode), state: {}, text: {} };
      for (const tool of tools) {
        const text = problemOf(results[tool], node[name], name, mode);
        const refused = isRefusal(results[tool][idOf(name, mode)]?.build ?? '');
        row.text[tool] = text;
        row.state[tool] = !text ? 'right' : refused ? 'refused' : 'wrong';
      }
      rows.push(row);
    }
  }
  const versions = tools.map((tool) => (bundlers[tool] ? `${tool} ${bundlers[tool]}` : tool));
  console.log('\nright / refused with a clear message / wrong\n');
  console.log(
    `| | programs | ${versions.join(' | ')} |\n| --- | --: |${' --: |'.repeat(tools.length)}`,
  );
  for (const form of new Set(rows.map((row) => row.form))) {
    const some = rows.filter((row) => row.form === form);
    const cells = tools.map((tool) =>
      ['right', 'refused', 'wrong']
        .map((state) => some.filter((row) => row.state[tool] === state).length)
        .join(' / '),
    );
    console.log(`| ${form} | ${some.length} | ${cells.join(' | ')} |`);
  }
  for (const tool of tools) {
    const groups = new Map();
    for (const row of rows) {
      if (row.state[tool] !== 'wrong') continue;
      const right = tools.filter((one) => row.state[one] === 'right');
      const key = `${row.name}: ${row.text[tool]}`;
      const group = groups.get(key) ?? groups.set(key, { forms: [], right: new Set() }).get(key);
      group.forms.push(row.form);
      for (const one of right) group.right.add(one);
    }
    console.log(`\nWrong in ${tool}: ${groups.size || 'nothing'}`);
    for (const [text, { forms, right }] of groups)
      console.log(
        `  ${text}\n      ${forms.join(', ')}; right in ${[...right].join(', ') || 'none of them'}`,
      );
  }
}
