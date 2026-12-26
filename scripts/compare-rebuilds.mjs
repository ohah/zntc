// Saves random changes to generated projects while watch() runs. After every save its output has
// to be the one of a new build. See "저장을 되풀이하는 비교" in docs/TESTING.md.
//
//   node scripts/compare-rebuilds.mjs [--seed 1] [--projects 6] [--saves 14] [--modes dev,minify]
//     [--core packages/core] [--addon <file>] [--jobs 3] [--keep <dir>]
//     [--against <folder of another @zntc/core>] [--against-addon <file>]
//
// Exits with 1 when a rebuild is wrong that compare-rebuilds.json does not list as known, and
// when a known one is right by now. With --against only rebuilds count that the other version
// gets right.

import { execFile, spawn } from 'node:child_process';
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { parseArgs } from 'node:util';
import { createContext, runInContext } from 'node:vm';

const MODES = {
  plain: { format: 'iife' },
  dev: { format: 'iife', devMode: true },
  minify: { format: 'iife', minify: true },
  minifySyntax: { format: 'iife', minifySyntax: true },
  splitting: { format: 'esm', splitting: true },
  'splitting+minify': { format: 'esm', splitting: true, minify: true },
  preserveModules: { format: 'esm', preserveModules: true },
  'react-native': { format: 'iife', platform: 'react-native' },
  'react-native+dev': { format: 'iife', platform: 'react-native', devMode: true },
};

const self = fileURLToPath(import.meta.url);
const { values: options } = parseArgs({
  options: {
    seed: { type: 'string', default: '1' },
    projects: { type: 'string', default: '6' },
    saves: { type: 'string', default: '14' },
    modes: { type: 'string', default: Object.keys(MODES).join(',') },
    core: { type: 'string', default: join(dirname(self), '../packages/core') },
    addon: { type: 'string' },
    against: { type: 'string' },
    'against-addon': { type: 'string' },
    jobs: { type: 'string', default: '3' },
    keep: { type: 'string' },
    // One mode of one version, in a process of its own.
    worker: { type: 'string' },
  },
});
const wait = (ms) => new Promise((done) => setTimeout(done, ms));

// ---- A project as data. A module reads only modules behind it in the list.

/** mulberry32: the same seed gives the same projects and saves everywhere. */
function random(seed) {
  let state = seed | 0;
  return () => {
    state = (state + 0x6d2b79f5) | 0;
    let mixed = Math.imul(state ^ (state >>> 15), 1 | state);
    mixed = (mixed + Math.imul(mixed ^ (mixed >>> 7), 61 | mixed)) ^ mixed;
    return ((mixed ^ (mixed >>> 14)) >>> 0) / 4294967296;
  };
}

class Project {
  modules = [];
  sideEffects = undefined;
  target = undefined;
  names = 0;

  constructor(seed) {
    this.random = random(seed);
    this.aliases = this.chance(0.5);
    const count = 7 + this.below(7);
    for (let i = 0; i < count; i++) this.modules.push(this.newModule(i === 0 ? 'ts' : undefined));
    for (const module of this.modules.toReversed()) {
      for (let i = this.below(3); i >= 0; i--) this.link(module, this.behind(module));
    }
  }

  below = (limit) => Math.floor(this.random() * limit);
  chance = (share) => this.random() < share;
  pick = (list) => list[this.below(list.length)];
  name = (prefix) => `${prefix}${this.names++}`;
  behind = (module) => this.modules.slice(this.modules.indexOf(module) + 1);
  find = (id) => this.modules.find((module) => module.id === id);

  value() {
    const n = this.below(1000);
    return this.pick([`${n}`, `'s${n}'`, `[${n % 10}, ${n % 7}]`, `{ k: ${n} }`, 'true', 'null']);
  }
  newExport() {
    const kind = this.pick([
      'const',
      'const',
      'const',
      'let',
      'function',
      'class',
      'enum',
      'local',
    ]);
    return { name: this.name('e'), kind, value: this.value() };
  }
  newModule(kind = this.pick(['ts', 'ts', 'ts', 'ts', 'ts', 'cjs', 'json'])) {
    return {
      id: this.name('m'),
      kind,
      folder: this.chance(0.3) ? 'lib/' : '',
      exports: Array.from({ length: 1 + this.below(4) }, () => this.newExport()),
      default: this.chance(0.4) ? this.value() : undefined,
      // export *, export * as, export { x as y } from, and everything that is read here
      stars: [],
      spaces: [],
      passed: [],
      uses: [],
      effect: this.chance(0.4),
    };
  }

  namesOf(module) {
    if (!module) return [];
    const own = module.exports.map(({ name }) => name);
    if (module.kind !== 'ts') return own;
    const starred = module.stars.flatMap((id) => this.namesOf(this.find(id)));
    return [...own, ...starred, ...[...module.spaces, ...module.passed].map(({ as }) => as)];
  }

  /** Lets `module` read one of the candidates, in one of the ways there are. */
  link(module, candidates) {
    const source = this.pick(candidates);
    if (!source || module.kind === 'json') return;
    const ways = ['named', 'default', 'object', 'require', 'dynamic'];
    if (source.kind === 'ts') ways.push('named', 'member', 'star', 'space', 'passed');
    const way = module.kind === 'cjs' ? 'require' : this.pick(ways);
    const name = this.pick(this.namesOf(source));
    const from = source.id;
    if (way === 'star') {
      if (!module.stars.includes(from)) module.stars.push(from);
    } else if (way === 'space') module.spaces.push({ from, as: this.name('n') });
    else if (way === 'passed') module.passed.push({ from, name, as: this.name('r') });
    else if (way === 'named' || way === 'member') {
      module.uses.push({ way, from, name, as: this.name('u') });
    } else if (way !== 'default' || source.default !== undefined || source.kind !== 'ts') {
      module.uses.push({ way, from, as: this.name('u') });
    }
  }

  /** Drops what reads names or files that are gone, until nothing is left to drop. */
  tidy() {
    const size = () =>
      this.modules.reduce(
        (sum, m) => sum + m.stars.length + m.spaces.length + m.passed.length + m.uses.length,
        0,
      );
    for (let before = -1; before !== size(); ) {
      before = size();
      for (const module of this.modules) {
        const alive = ({ from, name, way }) => {
          const source = this.find(from);
          if (!source || (name !== undefined && !this.namesOf(source).includes(name))) return false;
          return way !== 'default' || source.kind !== 'ts' || source.default !== undefined;
        };
        module.stars = module.stars.filter((id) => this.find(id));
        for (const key of ['spaces', 'passed', 'uses']) module[key] = module[key].filter(alive);
      }
    }
  }

  // ---- The files

  specifier(module, id) {
    const source = this.find(id);
    const file = source.id + { ts: '', cjs: '.cjs', json: '.json' }[source.kind];
    if (this.aliases && module.kind === 'ts' && source.folder) return `'@lib/${file}'`;
    if (module.folder === source.folder) return `'./${file}'`;
    return module.folder ? `'../${source.folder}${file}'` : `'./${source.folder}${file}'`;
  }

  code(module) {
    const lines = [];
    const shown = [];
    for (const { way, from, name, as } of module.uses) {
      const source = this.specifier(module, from);
      if (way === 'dynamic') {
        lines.push(`import(${source}).then((x) => globalThis.out('${module.id} later', x));`);
        continue;
      }
      if (way === 'named') lines.push(`import { ${name} as ${as} } from ${source};`);
      else if (way === 'default') lines.push(`import ${as} from ${source};`);
      else if (way === 'require') lines.push(`const ${as} = require(${source});`);
      else lines.push(`import * as ${as} from ${source};`);
      shown.push(way === 'member' ? `${as}.${name}` : as);
    }
    if (module.kind === 'cjs') {
      for (const { name, value } of module.exports) lines.push(`exports.${name} = ${value};`);
    } else {
      for (const id of module.stars) lines.push(`export * from ${this.specifier(module, id)};`);
      for (const { from, as } of module.spaces) {
        lines.push(`export * as ${as} from ${this.specifier(module, from)};`);
      }
      for (const { from, name, as } of module.passed) {
        lines.push(`export { ${name} as ${as} } from ${this.specifier(module, from)};`);
      }
      for (const { name, kind, value } of module.exports) {
        if (kind === 'function') lines.push(`export function ${name}() { return ${value}; }`);
        else if (kind === 'class') {
          lines.push(`export class ${name} { #value = ${value}; get() { return this.#value; } }`);
        } else if (kind === 'enum') lines.push(`export enum ${name} { A = ${value.length}, B }`);
        else if (kind === 'local') {
          lines.push(`const own_${name} = ${value}; export { own_${name} as ${name} };`);
        } else lines.push(`export ${kind} ${name} = ${value};`);
      }
      if (module.default !== undefined) lines.push(`export default ${module.default};`);
    }
    if (module.effect) lines.push(`globalThis.out('${module.id} runs');`);
    // Every file has a variable of this name, and reads it again when all of them have run.
    lines.push(
      `const own = '${module.id}'; globalThis.late.push(() => ['${module.id} own', own]);`,
    );
    if (shown.length) lines.push(`globalThis.out('${module.id}', ${shown.join(', ')});`);
    return `${lines.join('\n')}\n`;
  }

  files() {
    const files = {};
    for (const module of this.modules) {
      const path = module.folder + module.id;
      if (module.kind === 'json') {
        const values = module.exports.map(({ name, value }) => [name, value]);
        files[`${path}.json`] = JSON.stringify(Object.fromEntries(values));
      } else files[`${path}.${module.kind}`] = this.code(module);
    }
    const main = { kind: 'ts', folder: '' };
    files['main.ts'] = this.modules
      .filter((_, i) => i % 3 === 0 || i === this.modules.length - 1)
      .map(({ id }) => {
        const source = this.specifier(main, id);
        return `import * as all_${id} from ${source}; globalThis.out('main ${id}', all_${id});\n`;
      })
      .join('');
    files['package.json'] = JSON.stringify({ name: 'project', sideEffects: this.sideEffects });
    const paths = this.aliases ? { '@lib/*': ['./lib/*'] } : undefined;
    files['tsconfig.json'] = JSON.stringify({ compilerOptions: { paths, target: this.target } });
    return files;
  }

  // ---- The changes

  change() {
    const module = this.pick(this.modules);
    const script = this.pick(this.modules.filter(({ kind }) => kind === 'ts'));
    const known = this.pick(module.exports);
    const changes = {
      value: () => (known.value = this.value()),
      kind: () => (this.pick(script.exports).kind = this.newExport().kind),
      default: () => (script.default = script.default === undefined ? this.value() : undefined),
      effect: () => (module.effect = !module.effect),
      'add export': () => module.exports.push(this.newExport()),
      'drop export': () => module.exports.length > 1 && module.exports.splice(0, 1),
      'rename export': () => {
        const old = known.name;
        known.name = this.name('e');
        for (const { uses, passed } of this.modules) {
          for (const use of [...uses, ...passed]) if (use.name === old) use.name = known.name;
        }
      },
      'add import': () => this.link(module, this.behind(module)),
      'drop import': () => {
        const lists = [module.stars, module.spaces, module.passed, module.uses];
        this.pick(lists.filter(({ length }) => length))?.pop();
      },
      'add file': () => {
        const added = this.newModule();
        const at = 1 + this.below(this.modules.length);
        const reader = this.pick(this.modules.slice(0, at).filter(({ kind }) => kind === 'ts'));
        this.modules.splice(at, 0, added);
        this.link(added, this.behind(added));
        this.link(reader, [added]);
      },
      'drop file': () => this.modules.length > 4 && this.modules.splice(1 + this.below(4), 1),
      'package.json': () => (this.sideEffects = this.pick([undefined, false, true])),
      'tsconfig paths': () => (this.aliases = !this.aliases),
      'tsconfig target': () => (this.target = this.pick([undefined, 'es2017', 'es2022'])),
    };
    const often = ['value', 'value', 'add export', 'rename export', 'add import', 'add file'];
    const name = this.pick([...often, ...Object.keys(changes)]);
    changes[name]();
    this.tidy();
    return `${name} (${module.id})`;
  }
}

// ---- What a project prints

/** Runs in the page, too, so it uses nothing from outside. */
function print(value) {
  const seen = new Set();
  const text = (x) => {
    if (typeof x === 'function') return x.prototype?.get ? `new ${text(new x().get())}` : text(x());
    if (typeof x !== 'object' || x === null) return JSON.stringify(x) ?? 'undefined';
    if (seen.has(x)) return '...';
    seen.add(x);
    const keys = Object.keys(x).filter((key) => key !== '__esModule');
    return `{${keys.sort().map((key) => `${key}: ${text(x[key])}`)}}`;
  };
  return text(value);
}
const HARNESS = `${print}
  const lines = [];
  globalThis.late = [];
  globalThis.out = (...values) => {
    try { lines.push(values.map(print).join(' ')); }
    catch (error) { lines.push('cannot print: ' + error.message); }
  };`;

const LINES = '[...lines, ...late.map((read) => print(read()))]';

async function run(dir, files, isModule) {
  if (!files['main.js']) return 'no main.js';
  if (!isModule) {
    const reported = [];
    const page = createContext({ setTimeout, clearTimeout, queueMicrotask });
    // An import() that is left in the output is refused here, as there is no server.
    const refused = (error) => reported.push(`refused: ${error.message}`);
    process.on('unhandledRejection', refused);
    page.console = { log() {}, warn() {}, error: (...text) => reported.push(`error: ${text}`) };
    page.ErrorUtils = { reportFatalError: (error) => reported.push(`fatal: ${error.message}`) };
    runInContext(HARNESS, page);
    try {
      runInContext(files['main.js'], page, { timeout: 5000 });
    } catch (error) {
      reported.push(`throws: ${error.message}`);
    }
    await wait(5);
    process.off('unhandledRejection', refused);
    return [...runInContext(LINES, page), ...reported].sort().join('\n');
  }
  writeFileSync(join(dir, 'package.json'), '{"type":"module"}');
  const start = `${HARNESS}
    await import('./main.js').catch((error) => lines.push('throws: ' + error.message));
    setTimeout(() => { console.log(${LINES}.sort().join('\\n')); process.exit(0); }, 15);`;
  writeFileSync(join(dir, 'start.mjs'), start);
  return new Promise((done) =>
    execFile(process.execPath, [join(dir, 'start.mjs')], { timeout: 10_000 }, (error, out, text) =>
      done(out.trim() || `throws: ${text.slice(0, 200)}`),
    ),
  );
}

function read(dir, folder = '') {
  const files = {};
  if (!existsSync(join(dir, folder))) return files;
  for (const entry of readdirSync(join(dir, folder), { withFileTypes: true })) {
    const path = join(folder, entry.name);
    if (entry.isDirectory()) Object.assign(files, read(dir, path));
    else if (path.endsWith('.js')) files[path] = readFileSync(join(dir, path), 'utf8');
  }
  return files;
}

// ---- One mode of one version

/** Prints a line of JSON per project: for every save `right`, `unbuildable` or what is wrong. */
/**
 * Development code calls modules by number. A watch session keeps a number for every path it has
 * seen, a new build counts again, so the path takes its place before two outputs are compared.
 */
function withPaths(text) {
  const paths = new Map();
  let path;
  for (const [, opened, number] of text.matchAll(
    /^\t"(.+)"\(.*\) \{$|^\}, (\d+)(?:, \$_\d+)?\);$/gm,
  )) {
    if (opened) path = opened;
    else paths.set(number, `<${path}>`);
  }
  const named = (number) => paths.get(number) ?? number;
  return (
    text
      // Spaces stand where the declaration of a numbered name was.
      .replace(/^ +/gm, '')
      .replace(
        /(\$_|\binit_|\brequire_|__zntc_(?:run|fn)\(|^\}, )(\d+)/gm,
        (_, before, n) => before + named(n),
      )
      .replace(/\bscope\(\[([\d,]+)\]/g, (_, list) => `scope([${list.split(',').map(named)}]`)
  );
}

async function worker({ mode, core, addon, work }) {
  const { init, build, watch } = await import(pathToFileURL(join(core, 'dist/index.js')).href);
  init(addon);
  const loaded = process.report.getReport().sharedObjects.filter((path) => path.endsWith('.node'));
  console.log(JSON.stringify({ loaded }));
  const { splitting, preserveModules, ...rest } = MODES[mode];
  const many = splitting || preserveModules;
  for (let i = 0; i < Number(options.projects); i++) {
    const seed = Number(options.seed) + i;
    const project = new Project(seed * 7919);
    const [source, watched, fresh] = ['source', 'watched', 'fresh'].map((name) =>
      join(work, String(seed), name),
    );
    let files = {};
    const save = () => {
      const next = project.files();
      const paths = [...new Set([...Object.keys(files), ...Object.keys(next)])];
      const dirty = paths.filter((path) => files[path] !== next[path]);
      for (const path of dirty) {
        mkdirSync(dirname(join(source, path)), { recursive: true });
        if (path in next) writeFileSync(join(source, path), next[path]);
        else rmSync(join(source, path));
      }
      files = next;
      return dirty.length > 0;
    };
    save();
    const shared = {
      entryPoints: [join(source, 'main.ts')],
      entryNames: '[name]',
      logLevel: 'silent',
      platform: 'browser',
      ...(splitting && { splitting }),
      ...(preserveModules && { preserveModules }),
      ...rest,
    };
    const to = (dir) => (many ? { outdir: dir } : { outfile: join(dir, 'main.js') });
    const events = [];
    const ready = Promise.withResolvers();
    const watcher = watch({
      ...shared,
      ...to(watched),
      onReady: ready.resolve,
      onRebuild: (event) => events.push(event),
    });
    const started = await Promise.race([ready.promise.then(() => true), wait(10_000)]);
    const results = [];
    for (let j = 0; j < Number(options.saves); j++) {
      const what = project.change();
      events.length = 0;
      if (!save()) continue;
      rmSync(fresh, { recursive: true, force: true });
      const failure = await build({ ...shared, ...to(fresh), write: true }).then(
        ({ errors }) => errors?.length > 0,
        () => true,
      );
      // Then there is nothing to compare with. Whether the messages match is tested elsewhere.
      if (failure || !started) {
        results.push(['unbuildable', what]);
        await wait(300);
        continue;
      }
      const expected = read(fresh);
      const plain = rest.devMode ? withPaths : (text) => text;
      const texts = Object.entries(expected).map(([path, text]) => [path, plain(text)]);
      const same = () => {
        const actual = read(watched);
        return texts.every(([path, text]) => path in actual && plain(actual[path]) === text);
      };
      // One save of several files can arrive as several rebuilds.
      let quiet = Date.now();
      let count = 0;
      const limit = quiet + 5000;
      while (!same() && Date.now() < limit && (count === 0 || Date.now() - quiet < 800)) {
        if (events.length > count) {
          count = events.length;
          quiet = Date.now();
        }
        await wait(15);
      }
      if (same()) {
        results.push(['right', what]);
        continue;
      }
      const failed = events.findLast((event) => !event.success);
      if (failed && !events.at(-1).success) {
        results.push(['failed', what, String(failed.error ?? failed.errors?.[0]?.message)]);
        continue;
      }
      // Different text can still mean the same, for example with other short names.
      const [now, wanted] = [
        await run(watched, read(watched), many),
        await run(fresh, expected, many),
      ];
      if (now === wanted) results.push(['right', what]);
      else {
        const lines = wanted.split('\n');
        const odd = now.split('\n').find((line) => !lines.includes(line)) ?? 'lines are missing';
        results.push([events.length ? 'wrong' : 'no rebuild', what, odd.slice(0, 200)]);
      }
    }
    watcher.stop();
    console.log(JSON.stringify({ seed, results }));
  }
  process.exit(0);
}

// ---- All of them

function start(job) {
  const args = [self, '--worker', JSON.stringify(job)];
  for (const name of ['seed', 'projects', 'saves']) args.push(`--${name}`, options[name]);
  return new Promise((done) => {
    const child = spawn(process.execPath, args, {
      cwd: job.work,
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    let output = '';
    let errors = '';
    child.stdout.on('data', (data) => (output += data));
    child.stderr.on('data', (data) => (errors += data));
    child.on('exit', (code) => {
      const lines = output.split('\n').filter((line) => line.startsWith('{"'));
      const [first, ...projects] = lines.map((line) => JSON.parse(line));
      done({ code, errors, projects, loaded: first?.loaded?.join() });
    });
  });
}

async function main() {
  const work = mkdtempSync(join(options.keep ? resolve(options.keep) : tmpdir(), 'rebuilds-'));
  process.on('exit', () => options.keep || rmSync(work, { recursive: true, force: true }));
  process.on('SIGINT', () => process.exit(1));
  const versions = [
    { core: resolve(options.core), addon: options.addon && resolve(options.addon) },
  ];
  if (options.against) {
    const addon = options['against-addon'];
    versions.push({ core: resolve(options.against), addon: addon && resolve(addon) });
  }
  const modes = options.modes.split(',');
  const unknown = modes.find((mode) => !MODES[mode]);
  if (unknown) throw new Error(`no mode "${unknown}", there are ${Object.keys(MODES).join(', ')}`);
  const tasks = modes.flatMap((mode) =>
    versions.map((version, index) => ({ mode, index, ...version })),
  );
  const results = new Map();
  const next = async () => {
    for (let task = tasks.shift(); task; task = tasks.shift()) {
      const dir = join(work, `${task.mode}-${task.index}`);
      mkdirSync(dir, { recursive: true });
      results.set(`${task.mode} ${task.index}`, await start({ ...task, work: dir }));
    }
  };
  await Promise.all(Array.from({ length: Number(options.jobs) }, next));

  const { known } = JSON.parse(readFileSync(self.replace(/\.mjs$/, '.json'), 'utf8'));
  let bad = 0;
  const counts = ({ projects }) => {
    const all = projects.flatMap((project) => project.results).filter(([r]) => r !== 'unbuildable');
    return `${all.filter(([result]) => result === 'right').length} of ${all.length}`;
  };
  for (const mode of modes) {
    const ours = results.get(`${mode} 0`);
    const theirs = results.get(`${mode} 1`);
    if (theirs?.loaded !== undefined && theirs.loaded === ours.loaded) {
      throw new Error(`both versions use ${ours.loaded}`);
    }
    const problems = [];
    const listed = known.filter((entry) => entry.mode === mode);
    const seen = new Set();
    if (ours.code !== 0 || ours.projects.length < Number(options.projects)) {
      problems.push(`the process ended with ${ours.code}: ${ours.errors.trim().slice(-300)}`);
    }
    for (const { seed, results: saves } of ours.projects) {
      const other = theirs?.projects.find((project) => project.seed === seed)?.results;
      for (const [index, [result, what, detail]] of saves.entries()) {
        if (result === 'right' || result === 'unbuildable') continue;
        const entry = listed.find(({ project, save }) => project === seed && index + 1 >= save);
        if (entry) {
          seen.add(entry);
          continue;
        }
        if (theirs && other?.[index]?.[0] !== 'right') continue;
        problems.push(`project ${seed}, save ${index + 1}, ${what}: ${result}. ${detail}`);
      }
    }
    for (const entry of listed) {
      const project = ours.projects.find(({ seed }) => seed === entry.project);
      if (seen.has(entry) || !project || project.results.length < entry.save) continue;
      problems.push(
        `project ${entry.project} is right now, drop it from compare-rebuilds.json: ${entry.reason}`,
      );
    }
    bad += problems.length;
    const compared = theirs ? `, the other version ${counts(theirs)}` : '';
    const expected = seen.size > 0 ? `, ${seen.size} known` : '';
    console.log(
      `${problems.length ? 'FAIL' : 'ok  '} ${mode.padEnd(17)} ${counts(ours)} rebuilds are right${expected}${compared}`,
    );
    // A wrong module stays wrong, so the first ones tell the most.
    for (const problem of problems.slice(0, 3)) console.log(`       ${problem}`);
    if (problems.length > 3) console.log(`       and ${problems.length - 3} more`);
  }
  if (options.keep) console.log(`The projects are in ${work}`);
  process.exit(bad ? 1 : 0);
}

if (options.worker) {
  await worker(JSON.parse(options.worker));
} else await main();
