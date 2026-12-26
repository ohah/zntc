// ES modules are strict, whatever the output is. Files that are not strict stay that way.
import { describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

const MODULES = {
  'package.json': '{"type":"module"}',
  'strict.js': `export function self() { return this; } export const value = function () { return this; };
    export const assign = () => { try { undeclared_name = 1; return 'made a global'; } catch (e) { return e.name; } };
    export function mapped(first) { first = 'changed'; return arguments[0]; }
    export const own = { method() { return this === own; }, plain: [1].map(function () { return typeof this; })[0] };`,
  'main.js': `import { self, value, assign, mapped, own } from './strict.js';
    let top; try { other_undeclared = 1; top = 'made a global'; } catch (e) { top = e.name; }
    export const report = [typeof self(), typeof (0, value)(), assign(), mapped('given'), own.method(), own.plain, top];`,
};
const STRICT = 'undefined,undefined,ReferenceError,given,true,undefined,ReferenceError';

const SLOPPY = {
  ...MODULES,
  // What old packages do.
  'old.cjs': `exports.self = function () { return typeof this; }; exports.mapped = function (first) { first = 'changed'; return arguments[0]; };
    exports.assign = function () { old_global = 'set'; return typeof old_global; };
    exports.scope = function () { with ({ inside: 'with' }) return inside; }; exports.octal = 010;
    exports.evals = function () { eval('var made = "eval"'); return made; }; exports.callee = function () { return typeof arguments.callee; };`,
};
const OLD = 'object,changed,string,with,8,eval,function';
const READ_OLD =
  '[old.self(), old.mapped(1), old.assign(), old.scope(), old.octal, old.evals(), old.callee()]';

const FORMATS: Array<[string, string[]]> = [
  ['iife', ['--format=iife']],
  ['iife, ES5', ['--format=iife', '--target=es5']],
  ['iife with a name', ['--format=iife', '--global-name=lib']],
  ['umd', ['--format=umd', '--global-name=lib']],
  ['amd', ['--format=amd']],
  ['cjs', ['--format=cjs']],
  ['React Native', ['--platform=react-native']],
];
const LOAD = `globalThis.define = Object.assign((names, factory) => { globalThis.lib = factory(); }, { amd: false });
  const loaded = require('./out.cjs'); if (globalThis.lib) console.log(String(globalThis.lib.report));
  else if (loaded.report) console.log(String(loaded.report));`;

async function run(files: Record<string, string>, args: string[]) {
  const fixture = await createFixture({ ...files, 'load.cjs': LOAD });
  try {
    const built = await runZntcInDir(fixture.dir, [
      '--bundle',
      'main.js',
      ...args,
      '-o',
      'out.cjs',
    ]);
    expect(built.exitCode, built.stderr).toBe(0);
    let code = await Bun.file(join(fixture.dir, 'out.cjs')).text();
    // A name of a script is a global.
    code = code.replace(/^var lib ?=/, 'globalThis.lib =');
    await Bun.write(join(fixture.dir, 'out.cjs'), code);
    const child = spawnSync('node', ['load.cjs'], { cwd: fixture.dir, encoding: 'utf8' });
    return { code, printed: child.stderr + child.stdout };
  } finally {
    await fixture.cleanup();
  }
}

const print = (files: Record<string, string>, more = '') => ({
  ...files,
  'main.js': `${files['main.js']} console.log(String(report)); ${more}`,
});

describe('ES modules in scripts and CommonJS files are strict', () => {
  for (const [name, args] of FORMATS)
    for (const minify of [[], ['--minify']]) {
      const label = `${name}${minify.length ? ', minified' : ''}`;
      test(`only ES modules: ${label}`, async () => {
        const { printed } = await run(print(MODULES), [...args, ...minify]);
        expect(printed.split('\n')[0]).toBe(STRICT);
      });

      test(`next to a file that is not strict: ${label}`, async () => {
        const files = print(SLOPPY, `console.log(String(${READ_OLD}));`);
        files['main.js'] = `import old from './old.cjs'; ${files['main.js']}`;
        const { printed } = await run(files, [...args, ...minify]);
        expect(printed.split('\n').slice(0, 2)).toEqual([STRICT, OLD]);
      });
    }

  test.each([
    ['iife with a name', ['--format=iife', '--global-name=lib']],
    ['umd', ['--format=umd', '--global-name=lib']],
    ['amd', ['--format=amd']],
    ['cjs', ['--format=cjs']],
  ])('the exports leave the strict function: %s', async (_name, args) => {
    const files = { ...SLOPPY, 'main.js': `import old from './old.cjs'; ${MODULES['main.js']}` };
    expect((await run(files, args)).printed).toBe(`${STRICT}\n`);
  });

  test.each(FORMATS)('what others read stays in reach: %s', async (_name, args) => {
    // deep.js comes behind the barrel that passes its value on to a wrapped file.
    const files = {
      ...SLOPPY,
      'old.cjs': "exports.late = () => require('./late.js').read();",
      'late.js': "import { deep } from './barrel.js'; export const read = () => deep;",
      'barrel.js': "export { deep } from './deep.js'; export const two = 2;",
      'deep.js': "import { two } from './barrel.js'; export const deep = 'deep' + two;",
      'main.js': `import old from './old.cjs'; import './deep.js'; import * as all from './strict.js';
        const keys = (names) => Object.keys(names).join('/'), { self } = all;
        export const report = [old.late(), keys(all), typeof self()];`,
    };
    const { printed } = await run(print(files), args);
    expect(printed.split('\n')[0]).toBe('deep2,assign/mapped/own/self/value,undefined');
  });

  // require() wraps it. Its functions stand outside of the wrapper, except on React Native.
  test.each([
    ['iife', ['--format=iife']],
    ['cjs', ['--format=cjs']],
    ['React Native', ['--platform=react-native']],
    ['iife, chunks', ['--format=iife', '--splitting']],
    ['cjs, chunks', ['--format=cjs', '--splitting']],
    ['preserved files', ['--format=cjs', '--preserve-modules']],
  ])('a wrapped module next to a file that is not strict: %s', async (name, args) => {
    const fixture = await createFixture({
      'package.json': '{"type":"module"}',
      'old.cjs':
        "exports.sloppy = function () { return typeof this; }; exports.load = () => require('./strict.js');",
      'strict.js': `${MODULES['strict.js']} export function withDefault(value = this) { return typeof value; }`,
      'main.js': `import old from './old.cjs'; const { self, value, assign, mapped, withDefault } = old.load();
        console.log([typeof self(), typeof value(), assign(), mapped('given'), withDefault(), old.sloppy()].join()); import('./lazy.js');`,
      'lazy.js': 'export const lazy = 1;',
    });
    try {
      const split = args.some((arg) => arg === '--splitting' || arg === '--preserve-modules');
      const output = split ? ['--outdir', 'out'] : ['-o', 'out/main.js'];
      const built = await runZntcInDir(fixture.dir, ['--bundle', 'main.js', ...args, ...output]);
      expect(built.exitCode, built.stderr).toBe(0);
      await Bun.write(join(fixture.dir, 'out/package.json'), '{"type":"commonjs"}');
      const load = `globalThis.importScripts = (url) => require('./out/' + url); for (const f of require('fs').readdirSync('out'))
        if (/^chunk.*js$/.test(f)) require('./out/' + f); require('./out/main.js');`;
      const child = spawnSync('node', ['-e', load], { cwd: fixture.dir, encoding: 'utf8' });
      expect(child.stderr + child.stdout).toBe(
        'undefined,undefined,ReferenceError,given,undefined,object\n',
      );
      if (name === 'React Native') {
        const code = await Bun.file(join(fixture.dir, 'out/main.js')).text();
        // Its functions stand inside of the wrapper, which says it once.
        expect(code).toMatch(
          /__esm\((?:\(\) =>|function\(\)) \{\s*"use strict";[\s\S]*\bmapped = function\(first\) \{\s*first = /,
        );
      }
    } finally {
      await fixture.cleanup();
    }
  });

  test('a banner stays in front, and a polyfill is no module', async () => {
    const files = {
      ...print(MODULES),
      'fill.js': 'globalThis.filled = (function () { return typeof this; })();',
    };
    files['main.js'] += ' console.log(filled);';
    const args = ['--format=iife', '--banner:js=/* first */', '--polyfill=fill.js'];
    const { code, printed } = await run(files, args);
    expect(code.startsWith('/* first */\n')).toBe(true);
    expect(printed).toBe(`${STRICT}\nobject\n`);
  });

  test.each([
    ['iife', ['--format=iife']],
    ['iife, minified', ['--format=iife', '--minify']],
    ['cjs', ['--format=cjs']],
  ])('chunks: %s', async (_name, args) => {
    const fixture = await createFixture({
      ...print(SLOPPY, `console.log(String(${READ_OLD})); import('./lazy.js');`),
      'lazy.js': `import { self, assign } from './strict.js'; import old from './old.cjs';
        console.log(typeof self(), assign(), old.self());`,
    });
    try {
      const main = await Bun.file(join(fixture.dir, 'main.js')).text();
      await Bun.write(join(fixture.dir, 'main.js'), `import old from './old.cjs'; ${main}`);
      const built = await runZntcInDir(fixture.dir, [
        '--bundle',
        'main.js',
        ...args,
        '--splitting',
        '--outdir',
        'out',
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      await Bun.write(join(fixture.dir, 'out/package.json'), '{"type":"commonjs"}');
      // A page would load the other files with script elements.
      const load = `globalThis.importScripts = (url) => require('./out/' + url); for (const f of require('fs').readdirSync('out'))
        if (/^chunk.*js$/.test(f)) require('./out/' + f); require('./out/main.js');`;
      const child = spawnSync('node', ['-e', load], { cwd: fixture.dir, encoding: 'utf8' });
      expect(child.stderr + child.stdout).toBe(
        `${STRICT}\n${OLD}\nundefined ReferenceError object\n`,
      );
    } finally {
      await fixture.cleanup();
    }
  });
});
