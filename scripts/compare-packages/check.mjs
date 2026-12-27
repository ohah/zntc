// What scripts/compare-packages.mjs builds, how it runs an output and when an output is right. No
// part of it knows a bundler, so that others can be measured in the same way.

import { spawn } from 'node:child_process';
import * as fs from 'node:fs';
import { createRequire } from 'node:module';
import { dirname, join, resolve } from 'node:path';

/** How an entry loads the package. `named` imports a single export, so that the rest can be dropped. */
export const KINDS = ['static', 'dynamic', 'require', 'named'];

/** The kinds of one package: there is a `named` for each of its chosen exports. */
export const kindsOf = ({ named = [] }) => [
  ...KINDS.filter((kind) => kind !== 'named'),
  ...named.map((name) => `named ${name}`),
];
export const groupOf = (kind) => kind.split(' ')[0];

/** The format does not change what is dropped from a package, so a few modes are enough for `named`. */
export const isBuilt = (kind, mode) =>
  groupOf(kind) !== 'named' ||
  (mode.format === 'esm' &&
    !mode.target &&
    (!mode.splitting || (mode.minify && mode.platform === 'browser')));

/** The first, the middle and the last export, the default, and the ones that everybody uses. */
export function chooseNames(reference, wellKnown) {
  if (!reference) return [];
  const names = Object.keys(reference.names).filter(
    (name) =>
      name !== 'default' &&
      reference.names[name] !== 'undefined:undefined' &&
      /^[a-z_$][\w$]*$/i.test(name),
  );
  const chosen = [names[0], names[names.length >> 1], names.at(-1)].filter(Boolean);
  chosen.push(...wellKnown.filter((name) => names.includes(name)));
  if (reference.default !== 'undefined:undefined') chosen.push('default');
  return [...new Set(chosen)];
}

export function allModes() {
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
  all.push(
    { platform: 'browser', format: 'esm', target: 'es2017' },
    { platform: 'browser', format: 'iife', minify: true, target: 'es2017' },
    { platform: 'node', format: 'cjs', target: 'es2020' },
  );
  return all;
}
export const modeName = (mode) =>
  [mode.platform, mode.format, mode.splitting && 'splitting', mode.minify && 'minify', mode.target]
    .filter(Boolean)
    .join('+');

export function entryFile(index, { named }, kind, format) {
  // Names that differ only in case are the same file on some systems.
  if (groupOf(kind) === 'named') return `${index}.named${named.indexOf(kind.slice(6))}.mjs`;
  // Top-level await only exists in ES modules.
  if (kind === 'dynamic' && format !== 'esm') return `${index}.then.mjs`;
  return `${index}.${kind}.${kind === 'require' ? 'cjs' : 'mjs'}`;
}

/** An output must not find the packages. What it does not contain is missing for its users, too. */
export const inputs = (work) => join(work, 'in');

/** Writes a file for each kind and package. `installed` is the folder with their node_modules. */
export function writeEntries(work, packages, installed) {
  for (let dir = resolve(work); ; dir = dirname(dir)) {
    if (fs.existsSync(join(dir, 'node_modules')))
      throw new Error(`the outputs would find the packages in ${join(dir, 'node_modules')}`);
    if (dir === dirname(dir)) break;
  }
  fs.mkdirSync(inputs(work));
  fs.symlinkSync(resolve(installed, 'node_modules'), join(inputs(work), 'node_modules'));
  for (const [index, { name }] of packages.entries()) {
    const from = specifier(name);
    const write = (kind, code) =>
      fs.writeFileSync(join(inputs(work), `${index}.${kind}`), `${code}\n`);
    write('static.mjs', `import * as m from ${from}; __report(m);`);
    write('dynamic.mjs', `const m = await import(${from}); __report(m);`);
    write('then.mjs', `import(${from}).then(__report);`);
    write('require.cjs', `__report(require(${from}));`);
  }
  fs.writeFileSync(join(work, 'report.cjs'), REPORT);
}

/** The same for `named`, once Node has shown what the packages export. */
export function writeNamedEntries(work, packages) {
  for (const [index, { name, named }] of packages.entries()) {
    for (const [position, export_] of named.entries()) {
      const code = `import { ${export_} as value } from ${specifier(name)}; __reportValue(value);\n`;
      fs.writeFileSync(join(inputs(work), `${index}.named${position}.mjs`), code);
    }
  }
}

/** With a slash it is the package, not the module of Node with the same name. */
const specifier = (name) =>
  JSON.stringify(/^(buffer|events|process|util)$/.test(name) ? `${name}/` : name);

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
// A proxy may answer with anything.
const textOf = (value) => (typeof value === 'string' ? value : undefined);
const print = (result) => { require('fs').writeSync(1, '\\n@@' + JSON.stringify(result) + '\\n'); process.exit(0); };
globalThis.__report = (exported) => {
  let value;
  try { value = exported?.default; } catch (error) { value = 'throws ' + error.name; }
  print({ names: namesOf(exported), default: kindOf(value), defaultNames: namesOf(value) });
};
globalThis.__reportValue = (value) => {
  const shape = typeof value === 'function' && {
    called: textOf(value.name), length: Number(value.length), members: Object.getOwnPropertyNames(value.prototype ?? {}).sort(),
  };
  print({ value: kindOf(value), names: namesOf(value), ...shape });
};
process.on('uncaughtException', (error) => print({ error: (error?.name + ': ' + error?.message).split('\\n')[0].slice(0, 140) }));
`;

export const packageOf = (name) => name.match(/^(@[^/]+\/)?[^/]+/)[0];

/** The version of each package. Another one, or none, would compare something else than the last run. */
export function checkVersions(names, installed) {
  const read = (...path) => JSON.parse(fs.readFileSync(join(installed, ...path), 'utf8'));
  const { dependencies } = read('package.json');
  const versions = {};
  const wrong = [...new Set(names.map(packageOf))].flatMap((name) => {
    if (!dependencies[name]) return [`${name} is not in ${join(installed, 'package.json')}`];
    if (!fs.existsSync(join(installed, 'node_modules', name))) return [`${name} is not installed`];
    // An older version next to the newest one has an alias: "npm:lru-cache@5.1.1".
    const pinned = dependencies[name].split('@').at(-1);
    versions[name] = read('node_modules', name, 'package.json').version;
    return versions[name] === pinned ? [] : [`${name} is ${versions[name]}, not ${pinned}`];
  });
  if (wrong.length === 0) return versions;
  const install = 'bun install --frozen-lockfile --ignore-scripts --cwd scripts/compare-packages';
  throw new Error(`the packages are not ready, run "${install}":\n  ${wrong.join('\n  ')}`);
}

/** What Node shows for a package. A mode of Node in which the package fails says nothing. */
export const references = (nodes, name, kind) =>
  nodes.map((node) => node[`${name}|${kind}`]).filter((result) => result && !result.error);

// ---------------------------------------------------------------------------------------------
// The check

export function run(file, cwd, folder, node = process.execPath) {
  return new Promise((done) => {
    const args = ['--no-warnings', '-r', join(folder, 'report.cjs'), file];
    const child = spawn(node, args, { cwd });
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

/** Returns a function that lists the names which a script uses, but which nothing declares. Their
 *  declaration or import was dropped. It finds them in functions that nobody calls here, too. */
export function openUndeclared(installed) {
  const load = createRequire(join(resolve(installed), 'package.json'));
  const { parse } = load('acorn');
  const { analyze } = load('eslint-scope');
  const { builtin, browser, node, worker, serviceworker } = load('globals');
  const known = new Set([
    ...[builtin, browser, node, worker, serviceworker].flatMap(Object.keys),
    ...Object.getOwnPropertyNames(Object.prototype),
    '__report',
    '__reportValue',
    'arguments',
    // Some packages ask for these without "typeof".
    'ActiveXObject',
    'Bun',
    'Deno',
    'WebKitCSSMatrix',
  ]);
  const options = { ecmaVersion: 'latest', ranges: true, allowReturnOutsideFunction: true };
  return (text, sourceType) => {
    const program = parse(text, { ...options, sourceType });
    const { globalScope } = analyze(program, { ecmaVersion: 2026, sourceType });
    const asked = new Set();
    const unreachable = new WeakSet();
    // A bundler can replace typeof loader with "undefined" and leave the
    // comparison in place. Return true only for a provably false test,
    // so other uses of the very same name still need a declaration.
    const visit = (value, skipped = false) => {
      if (skipped) {
        if (value.type === 'Identifier') unreachable.add(value);
      } else if (value.type === 'UnaryExpression' && value.operator === 'typeof') {
        asked.add(value.argument.name);
      } else if (value.type === 'LogicalExpression' && value.operator === '&&') {
        const leftIsFalse = visit(value.left);
        visit(value.right, leftIsFalse);
        return leftIsFalse;
      } else if (value.type === 'IfStatement' || value.type === 'ConditionalExpression') {
        const testIsFalse = visit(value.test);
        visit(value.consequent, testIsFalse);
        if (value.alternate) visit(value.alternate);
        return;
      } else if (
        value.type === 'BinaryExpression' &&
        (value.operator === '==' || value.operator === '===') &&
        value.left.type === 'Literal' &&
        value.right.type === 'Literal' &&
        typeof value.left.value === 'string' &&
        typeof value.right.value === 'string'
      ) {
        return value.left.value !== value.right.value;
      }
      for (const child of Object.values(value))
        if (child && typeof child === 'object') visit(child, skipped);
    };
    visit(program);
    const names = globalScope.through
      .filter(({ identifier }) => !unreachable.has(identifier))
      .map(({ identifier }) => identifier.name);
    return [...new Set(names)].filter((name) => !known.has(name) && !asked.has(name)).sort();
  };
}

export const firstLine = (text) => String(text).split('\n')[0].slice(0, 160);

const typeOf = (value) => value?.split(':')[0];

/** What a bundled package lacks compared to Node, or null. More names are fine: Node only finds the
 *  names of a CommonJS package that it can see without running it. */
function missing(result, node, mode, strict) {
  if (!result) return 'no result';
  if (result.build) return `does not build: ${result.build}`;
  if (result.error) return `does not run: ${result.error}`;
  if (typeOf(result.value) !== typeOf(node.value))
    return `the value is ${result.value}, not ${typeOf(node.value)}`;
  // Short names are the point of minify, and two functions of one file cannot have the same.
  // Nor does "export default function () {}" have one, but Node calls it "default".
  const [called, wanted] = [result.called, node.called].map((name) =>
    String(name).replace(/\$\d+$/, ''),
  );
  if (strict && node.called && !mode.minify && wanted !== 'default' && called !== wanted)
    return `the function is called "${result.called}", not "${node.called}"`;
  if (result.length !== node.length)
    return `the function has ${result.length} parameters, not ${node.length}`;
  const lost = node.members?.find((member) => !result.members.includes(member));
  if (lost) return `the prototype has no ${lost}`;
  for (const [name, kind] of Object.entries(node.names)) {
    if (name === 'default' || kind === 'undefined:undefined') continue;
    if (typeOf(result.names[name]) !== typeOf(kind))
      return `${name} is ${result.names[name] ?? 'missing'}, not ${typeOf(kind)}`;
  }
  if (node.value) return null;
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
  if (!result?.names || !usual?.names || kind === 'require' || result.value) return null;
  for (const [export_, value] of Object.entries(usual.names)) {
    if (value === 'undefined:undefined') continue;
    if (typeOf(result.names[export_]) !== typeOf(value))
      return `${export_} is ${result.names[export_] ?? 'missing'}, but ${typeOf(value)} in "${kind === 'static' ? '' : 'static '}esm"`;
  }
  return null;
}

/** Without `strict` only what a user of the output can notice counts: not that a function is called
 *  "add2", and not that a function uses a name that is gone, as long as nobody calls it. */
export function problem(results, nodes, name, kind, mode, strict = true) {
  const result = results[[name, kind, modeName(mode)].join('|')];
  const problems = references(nodes, name, kind).map((node) => missing(result, node, mode, strict));
  if (problems.every(Boolean)) {
    // Without a default of its own, the package has another file for ES modules.
    const own = results[[name, 'static', modeName(mode)].join('|')];
    const otherFile =
      kind !== 'require' &&
      !result?.value &&
      result?.default === 'undefined:undefined' &&
      own?.default === result.default;
    if (!otherFile || !problems[0].startsWith('default')) return problems[0];
  }
  const different = differs(results, name, kind, mode);
  if (different || !strict || !result.undeclared?.length) return different;
  return `uses ${result.undeclared.slice(0, 5).join(', ')}, which nothing declares`;
}

export function findRule(rules, text, name, kind, mode) {
  return rules.find(
    (rule) =>
      (!rule.packages || rule.packages.includes(name)) &&
      (!rule.kinds || rule.kinds.includes(groupOf(kind))) &&
      (!rule.message || text.includes(rule.message)) &&
      Object.entries(rule.mode ?? {}).every(([key, value]) => mode[key] === value),
  );
}
