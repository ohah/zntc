// In a single file, a module behind import() that only declares functions and constants has no
// wrapper. What it imports still runs when it is loaded, once and in its place.
import { describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

const FILES = {
  'package.json': '{"type":"module"}',
  'log.js': 'globalThis.log ??= []; log.push("log");',
  'first.js': 'log.push("first"); export const first = () => "f";',
  'second.js':
    'import "./log.js"; log.push("second"); export let count = 0; export const add = () => ++count;',
  'third.js': 'log.push("third"); export default class Third { name = "t"; }',
  // Functions and constants only.
  'plain.js': `import { add, count } from './second.js'; import Third from './third.js'; import { loop } from './loop.js';
    const LIMIT = -3, LIST = ['a', { b: null }], PATTERN = /x+/g; export const TEXT = 'text';
    export let state; export function use() { state = add(); return [LIMIT, LIST.length, PATTERN.source, count, new Third().name, loop()].join(); }
    export default use;`,
  'loop.js': "import { TEXT } from './plain.js'; export function loop() { return TEXT; }",
  'outer.js':
    "import './first.js'; export { default, TEXT } from './plain.js'; import * as all from './plain.js'; export const keys = () => Object.keys(all);",
  'late.js': "log.push('late'); export const late = 1;",
  'effect.js':
    "import './late.js'; import { TEXT } from './plain.js'; import { first } from './first.js'; log.push('effect ' + TEXT + first());",
  'entry.js': `globalThis.log = ['start'];
    const { default: use, keys, TEXT } = await import('./outer.js');
    log.push(use(), keys().join(), TEXT); await import('./effect.js');
    console.log(log.join('|'), globalThis.after); globalThis.after = 1;`,
};

const FORMS: Array<[string, string[]]> = [
  ['ES module', []],
  ['minified', ['--minify']],
  ['minified syntax', ['--minify-syntax']],
  ['names of functions', ['--minify', '--keep-names']],
];

describe('modules without a wrapper behind import()', () => {
  test.each(FORMS)('%s', async (_name, args) => {
    const fixture = await createFixture(FILES);
    try {
      const execute = (file: string) => {
        const child = spawnSync('node', [file], { cwd: fixture.dir, encoding: 'utf8' });
        return child.stderr + child.stdout;
      };
      const built = await runZntcInDir(fixture.dir, [
        '--bundle',
        'entry.js',
        '--format=esm',
        ...args,
        '-o',
        'out.js',
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      expect(execute('out.js')).toBe(execute('entry.js'));
      const code = await Bun.file(join(fixture.dir, 'out.js')).text();
      if (!args.length) {
        expect(code).toMatch(/init_second = __esm/);
        expect(code).not.toMatch(/init_(plain|loop)\b/);
      }
    } finally {
      await fixture.cleanup();
    }
  });
});

const HOLES = {
  'package.json': '{"type":"module"}',
  'strict.js': 'export function plain() { return this; } export default function () { return 1; }',
  'old.cjs': 'exports.touch = function () { return ""; };',
  'whole.js':
    'export const TEXT = "text"; export let count = 0; export function up() { return ++count; }',
  // A module that somebody loads as a whole keeps its wrapper and its object.
  'loaded.js': `import unnamed, { plain } from './strict.js'; import { up } from './whole.js'; up();
    const whole = () => require('./whole.js'); export const result = [Object.keys(whole()).join(), whole().count, plain(), unnamed()].join('|');`,
  'entry.js': 'import("./loaded.js").then((all) => console.log(all.result));',
};
const WITH_COMMONJS = {
  ...HOLES,
  'loaded.js': `import old from './old.cjs'; ${HOLES['loaded.js']} old.touch();`,
};

test.each([
  ['esm', []],
  ['cjs', []],
  ['iife', []],
  ['umd', []],
  ['iife', ['--target=es5']],
])('--format=%s %p keeps wrappers that do more than wait', async (format, args) => {
  for (const files of [HOLES, WITH_COMMONJS]) {
    const fixture = await createFixture(files);
    try {
      for (const minify of [[], ['--minify']]) {
        const out = `out.${format === 'esm' ? 'mjs' : 'cjs'}`;
        const built = await runZntcInDir(fixture.dir, [
          '--bundle',
          'entry.js',
          `--format=${format}`,
          ...args,
          ...minify,
          '-o',
          out,
        ]);
        expect(built.exitCode, built.stderr).toBe(0);
        const child = spawnSync('node', [out], { cwd: fixture.dir, encoding: 'utf8' });
        expect(child.stderr + child.stdout).toBe('TEXT,count,up|1||1\n');
        const code = await Bun.file(join(fixture.dir, out)).text();
        // A script that also contains a sloppy file cannot keep a function strict without it.
        if (!minify.length)
          expect(code.includes('init_strict')).toBe(files === WITH_COMMONJS && format !== 'esm');
      }
    } finally {
      await fixture.cleanup();
    }
  }
});
