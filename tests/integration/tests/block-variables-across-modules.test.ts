// ES5 output turns `let`, `const` and `class` of a block into `var`. At the top of a module such
// a variable belongs to the whole bundle, so other modules must not use its name.
import { describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

/** The same variables in each module, with values of its own. */
const moduleSource = (id: string) => `
const log = (name, read) => globalThis.reads.push(['${id}.' + name, read]);
export let read;
if (globalThis) {
  const value = '${id}', second = '${id}2';
  read = () => value + second;
  function inner() { return value; }
  log('if', () => inner());
}
{ let value = '${id}3'; { log('nested', () => value); } }
{ const { value, deep: [item] = [] } = { value: '${id}4', deep: ['${id}5'] }; log('pattern', () => value + item); }
{ class Thing { static id = '${id}6'; static self() { return Thing.id; } } const { self } = Thing; log('class', () => Thing.id + self()); }
{ const Thing = class { static id = '${id}7'; }; log('class expression', () => Thing.id); }
{ function late() { return '${id}8'; } function* steps() { yield '${id}9'; } log('functions', () => late() + steps().next().value); }
switch ('${id}') { case 'z': break; default: const choice = '${id}10'; log('switch', () => choice); }
for (const entry of ['${id}11', '${id}12']) { const copy = entry; log('for of', () => entry + copy); }
for (let index = 0; index < 2; index++) log('for', () => '${id}' + index);
for (const plain of ['${id}13']) { let last = plain; globalThis.reads.push(['${id}.plain', last]); }
try { throw '${id}14'; } catch (error) { const kept = error; log('catch', () => error + kept); }
label: { const labelled = '${id}15'; log('label', () => labelled); break label; }
const outside = '${id}16';
{ const outside = '${id}17'; log('same name', () => outside); }
log('outside', () => outside);
{ const URL = '${id}18', init_a = '${id}19', __name = '${id}20'; log('taken names', () => URL + init_a + __name); }
`;

const SHOW = `console.log(globalThis.reads.map(([name, value]) =>
  name + '=' + (typeof value === 'function' ? value() : value)).join('\\n'));`;

const FILES = {
  'package.json': '{"type":"module"}',
  'start.js': 'globalThis.reads = []; export {};',
  'a.js': moduleSource('a'),
  'b.js': moduleSource('b'),
  'c.js': moduleSource('c'),
  'globals.js': `globalThis.reads.push(['globals', [typeof URL, typeof value, typeof Thing].join()]); export {};`,
  'static.js': `import './start.js'; import { read as a } from './a.js'; import { read as b } from './b.js';
    import './c.js'; import './globals.js'; globalThis.reads.push(['exports', a() + b()]); ${SHOW}`,
  'lazy.js': `import './start.js';
    import('./a.js').then((a) => import('./b.js').then((b) => import('./c.js').then(() => import('./globals.js'))
      .then(() => { globalThis.reads.push(['exports', a.read() + b.read()]); ${SHOW} })));`,
  'required.js': `require('./start.js'); const a = require('./a.js'), b = require('./b.js'); require('./c.js');
    require('./globals.js'); globalThis.reads.push(['exports', a.read() + b.read()]); ${SHOW}`,
};

// The top-level name of the second file has to change, and must not get the new name of the
// variable that is in a block of its function.
const INNER = {
  'package.json': '{"type":"module"}',
  'static.js': `import { read } from './first.js'; import { mix } from './second.js'; console.log(read(), mix());`,
  'first.js': "const state = 'first'; export const read = () => state;",
  'second.js': `const state = (text) => 'second ' + text;
    export const mix = () => { const outer = state; { const state = 'inner'; return outer(state); } };`,
};

const FORMS: Array<[string, string, string[]]> = [
  ['one scope', 'static.js', ['--target=es5', '--format=iife']],
  ['one scope, ES module', 'static.js', ['--target=es5', '--format=esm']],
  ['import() in one file', 'lazy.js', ['--target=es5', '--format=esm']],
  ['require() of ES modules', 'required.js', ['--target=es5', '--format=iife']],
  ['chunks', 'lazy.js', ['--target=es5', '--format=esm', '--splitting']],
  ['React Native', 'static.js', ['--platform=react-native']],
  ['React Native 0.85', 'static.js', ['--platform=react-native', '--rn-version=0.85']],
  ['React Native, development', 'static.js', ['--platform=react-native', '--dev']],
];

describe('block variables of different modules stay apart', () => {
  for (const [name, entry, args, files = FILES] of [
    ...FORMS,
    ...FORMS.filter(([, entry]) => entry === 'static.js').map(
      ([name, entry, args]) => [`${name}, in a function`, entry, args, INNER] as const,
    ),
  ])
    for (const minify of [false, true])
      test(`${name}${minify ? ', minified' : ''}`, async () => {
        const fixture = await createFixture(files);
        try {
          const execute = (file: string) => {
            const child = spawnSync('node', [file], { cwd: fixture.dir, encoding: 'utf8' });
            expect(child.stderr).toBe('');
            // React Native starts modules when they are used, so their order can differ.
            return child.stdout.trim().split('\n').sort();
          };
          const native = execute(entry === 'required.js' ? 'static.js' : entry);
          const built = await runZntcInDir(fixture.dir, [
            '--bundle',
            entry,
            ...args,
            ...(minify ? ['--minify'] : []),
            ...(args.includes('--splitting') ? ['--outdir', 'out'] : ['-o', `out/${entry}`]),
          ]);
          expect(built.exitCode, built.stderr).toBe(0);
          if (!args.includes('--format=esm'))
            writeFileSync(join(fixture.dir, 'out/package.json'), '{"type":"commonjs"}');
          expect(execute(`out/${entry}`)).toEqual(native);
        } finally {
          await fixture.cleanup();
        }
      });
});
