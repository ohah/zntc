// `ns.f()` hands the namespace to `f` as `this`. A function that reads `this` can read every name of
// the file, so they stay, and the call is made on the namespace. All other calls keep only what they name.
import { describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

const names = (name: string) =>
  `export const marker = 'marker'; export const unused = 'UNUSED_${name}.';`;
const direct = 'import * as ns from "./dep.mjs"; ';
const passed = 'import { ns } from "./hub.mjs"; ';

// name: [what dep.mjs exports, what reads it, other files]
type Case = [declared: string, used: string, others?: Record<string, string>];
const READS_THIS: Record<string, Case> = {
  call: ['export function read() { return this.marker; }', `${direct}show(ns.read());`],
  tag: ['export function read() { return this.marker; }', `${direct}show(ns.read\`x\`);`],
  optional: ['export function read() { return this.marker; }', `${direct}show(ns?.read?.());`],
  beside_value: [
    'export function read() { return this.marker; }',
    `${direct}show(ns.read(), Object.keys(ns).join());`,
  ],
  beside_spread: [
    'export function read(a) { return this.marker + a; }',
    `${direct}show(ns.read(1), ns.read(...[1]));`,
  ],
  parentheses: ['export function read() { return this.marker; }', `${direct}show((ns.read)());`],
  spread: [
    'export function read(a) { return this.marker + a; }',
    `${direct}show(ns.read(...[1]));`,
  ],
  parameter: ['export function read(a = this.marker) { return a; }', `${direct}show(ns.read());`],
  arrow_inside: [
    'export function read() { return (() => this.marker)(); }',
    `${direct}show(ns.read());`,
  ],
  async_function: [
    'export async function read() { return this.marker; }',
    `${direct}ns.read().then(show);`,
  ],
  generator: ['export function* read() { yield this.marker; }', `${direct}show(...ns.read());`],
  eval_inside: [
    "export function read() { return eval('this.marker'); }",
    `${direct}show(ns.read());`,
  ],
  expression: [
    'export const read = function () { return this.marker; };',
    `${direct}show(ns.read());`,
  ],
  default_export: [
    'export default function () { return this.marker; }',
    `${direct}show(ns.default());`,
  ],
  star: [
    'export function read() { return this.marker; }',
    'import * as ns from "./hub.mjs"; show(ns.read());',
    { 'hub.mjs': 'export * from "./dep.mjs";' },
  ],
  passed_on: [
    'export function read() { return this.marker; }',
    `${passed}show(ns.read());`,
    { 'hub.mjs': 'export * as ns from "./dep.mjs";' },
  ],
  passed_on_import: [
    'export function read() { return this.marker; }',
    `${passed}show(ns.read());`,
    { 'hub.mjs': 'import * as ns from "./dep.mjs"; export { ns };' },
  ],
  required: [
    'export function read() { return this.marker; }',
    'import { read } from "./hub.cjs"; show(read);',
    { 'hub.cjs': 'exports.read = require("./dep.mjs").read();' },
  ],
};
const READS_NOTHING: Record<string, Case> = {
  no_receiver: [
    'export function read() { "use strict"; return String(this); }',
    `${direct}show((0, ns.read)());`,
  ],
  no_this: [
    'export function read() { return function () { return this; } ? 1 : 2; }',
    `${direct}show(ns.read());`,
  ],
  arrow: ['export const read = () => typeof this;', `${direct}show(ns.read());`],
  async_without: ['export async function read() { return 1; }', `${direct}ns.read().then(show);`],
  generator_without: ['export function* read() { yield 1; }', `${direct}show(...ns.read());`],
  constructed: [
    'export class Box { constructor() { this.value = 5; } }',
    `${direct}show(new ns.Box().value);`,
  ],
  not_called: ['export function read() { return this.marker; }', `${direct}show(typeof ns.read);`],
  passed_on_without: [
    'export const read = () => 1;',
    `${passed}show(ns.read());`,
    { 'hub.mjs': 'export * as ns from "./dep.mjs";' },
  ],
};

const files: Record<string, string> = {
  'package.json': '{"type":"module"}',
  // The default of a CommonJS file is its exports object.
  'commonjs/dep.cjs':
    "exports.marker = 'marker'; exports.read = function () { return this.marker; };",
  'commonjs/use.mjs': 'import dep from "./dep.cjs"; console.log("commonjs", dep.read());',
  'quiet/dep.cjs': "exports.unused = 'UNUSED_quiet.'; exports.read = function () { return 1; };",
  'quiet/use.mjs': 'import dep from "./dep.cjs"; console.log("quiet", dep.read());',
};
const cases = Object.entries({ ...READS_THIS, ...READS_NOTHING });
for (const [name, [declared, used, others]] of cases) {
  files[`${name}/dep.mjs`] = `${names(name)} ${declared}`;
  files[`${name}/use.mjs`] =
    `const show = (...values) => console.log('${name}', ...values); ${used}`;
  for (const [file, text] of Object.entries(others ?? {})) files[`${name}/${file}`] = text;
}
files['entry.mjs'] = ['commonjs', 'quiet', ...cases.map(([name]) => name)]
  .map((name) => `import './${name}/use.mjs';`)
  .join('\n');
files['second.mjs'] = files['entry.mjs'];

const FORMS: Array<[form: string, args: string[], extension: string]> = [
  ['React Native', ['--platform=react-native'], '.cjs'],
  ['React Native, minified', ['--platform=react-native', '--minify'], '.cjs'],
  ['React Native, CommonJS', ['--platform=react-native', '--format=cjs'], '.cjs'],
  ['browser', ['--platform=browser', '--format=iife'], '.cjs'],
  ['browser, minified', ['--platform=browser', '--format=iife', '--minify'], '.cjs'],
  ['ES5', ['--platform=browser', '--format=iife', '--target=es5'], '.cjs'],
  ['modules', ['--platform=node', '--format=esm'], '.mjs'],
  ['chunks', ['second.mjs', '--platform=node', '--format=esm', '--splitting'], ''],
  ['chunks, CommonJS', ['second.mjs', '--platform=node', '--format=cjs', '--splitting'], ''],
  ['a file for each module', ['--platform=node', '--format=cjs', '--preserve-modules'], ''],
];

describe('calls on a namespace', () => {
  test.each(FORMS)('%s', async (_form, args, extension) => {
    const fixture = await createFixture(files);
    try {
      const run = (file: string) => {
        const child = spawnSync('node', [file], { cwd: fixture.dir, encoding: 'utf8' });
        return (child.stderr + child.stdout).split('\n').sort().join('\n');
      };
      const output = extension ? ['-o', `out${extension}`] : ['--outdir', 'dist'];
      const built = await runZntcInDir(fixture.dir, ['--bundle', 'entry.mjs', ...args, ...output]);
      expect(built.exitCode, built.stderr).toBe(0);
      const commonjs = args.includes('--format=cjs');
      if (!extension)
        await Bun.write(
          join(fixture.dir, 'dist/package.json'),
          JSON.stringify({ type: commonjs ? 'commonjs' : 'module' }),
        );
      const expected = run('entry.mjs');
      expect(expected).toContain('call marker');
      expect(run(extension ? `out${extension}` : 'dist/entry.js')).toBe(expected);
      if (args.includes('--preserve-modules')) return; // Each file keeps its exports there.
      const outputs = extension
        ? [join(fixture.dir, `out${extension}`)]
        : readdirSync(join(fixture.dir, 'dist')).map((file) => join(fixture.dir, 'dist', file));
      const text = outputs.map((file) => readFileSync(file, 'utf8')).join('\n');
      // Chunks keep all of a CommonJS file.
      const small = [...(extension ? ['quiet'] : []), ...Object.keys(READS_NOTHING)];
      const kept = small.filter((name) => text.includes(`UNUSED_${name}.`));
      expect(kept).toEqual([]);
    } finally {
      await fixture.cleanup();
    }
  });
});
