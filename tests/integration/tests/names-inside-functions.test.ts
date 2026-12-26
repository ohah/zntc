import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

const LETTERS = [...'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_$0123456789'];

const PARAMETERS = LETTERS.map((letter) => 'p_' + letter);
/** Functions with a parameter for every letter: a name that is not kept free always collides. */
const ALL_LETTERS = [
  ['Named', 'first + second + top'],
  ['Default', "make('x', 'y')"],
  ['Namespace', 'values.first + values.default(1, 2) + typeof values.raise'],
  ['WholeNamespace', 'values[key] + Object.keys(values).length'],
  ['Barrel', 'renamed + third(1, 2) + fourth'],
  ['WholeBarrel', 'barrel[key2] + barrel.fourth + barrel.inner.second'],
  ['InnerNamespace', 'inner.first + inner.second + typeof inner[key]'],
  ['ImportedNamespace', 'passed.first + passed.default(1, 2)'],
  ['Common', 'member(1, 2) + other + common.member(3, 4)'],
  [
    'Required',
    "require('./needed.js').needed + require('./needed.js').default('z') + require('./common.cjs').other",
  ],
  ['External', "base('/a/b.c') + paths.dirname('/a/b') + joined('a', 'b')"],
  ['Class', 'new Counter(1).add(2).value + typeof Counter.make'],
  ['Live', 'typeof live + typeof raise(0) + typeof changed'],
  [
    'Helpers',
    "[...'ab', ...[first]].join() + ({ ...{ second } }).second + (({ a: [x9] }) => x9)({ a: 'q' })",
  ],
]
  .map(
    ([name, read]) =>
      `export const all${name} = () => ((${PARAMETERS}) => [${read}, ${PARAMETERS.join('+')}])(${PARAMETERS.map((_, i) => i)});`,
  )
  .join('\n');

/**
 * A variable in a function may have the name of a variable around it that the function does not
 * use. Every way to use something from outside has to keep the two apart. The parameters come
 * first in each function, so they get the shortest names, like the variables of the files.
 */
const FILES = {
  'package.json': '{"type":"module"}',
  'entry.js': `import * as cases from './cases.js';
(async () => {
  const results = {};
  for (const name of Object.keys(cases).sort()) {
    try { results[name] = await cases[name]('p1', 'p2') } catch (error) { results[name] = String(error) }
  }
  console.log(JSON.stringify(results));
})();`,
  // Node has no `require` in a module, the bundler has.
  'native.js': `import { createRequire } from 'node:module';
globalThis.require = createRequire(import.meta.url);
await import('./entry.js');`,
  'values.js': `export const first = 'first', second = 'second';
export let live = 0;
export function raise(by) { live += by; return live }
export class Counter { static made = 0; constructor(start) { Counter.made++; this.value = start } static make(start, by) { return new Counter(start + by) } add(by) { return Counter.make(this.value, by) } }
export default function (one, two) { return first + one + two }`,
  'barrel.js': `export { first as renamed, raise } from './values.js';
export * from './more.js';
export * as inner from './values.js';`,
  'more.js': `import { second } from './values.js';
export const third = (one, two) => second + one + two;
export const fourth = 'fourth';`,
  'external.js': `import { basename as e, join as a } from 'node:path';
import * as t from 'node:path';
export { e as base, a as joined, t as paths };`,
  'passed.js': `import * as passed from './values.js';
export { passed };`,
  'common.cjs': `const local = 'local';
exports.member = (one, two) => local + one + two;
exports.other = 'other';
exports.blocks = function (one, two) {
  var result = [], own = 'own';
  { function inBlock() { return one } result.push(inBlock()) }
  result.push(own, two);
  { let own = 'inner'; { function own2() { return own } result.push(own2()) } }
  result.push(own);
  { async function later() { return 1 } result.push(typeof later) }
  result.push(own, one);
  return result;
};
exports.evaluated = function (one, two) { var kept = 'kept'; return [eval('one + two + kept'), local] };`,
  'needed.js': `export const needed = 'needed';
export default (one) => needed + one;`,
  'cases.js': `import make, { first, second, live, raise, Counter } from './values.js';
import * as values from './values.js';
import * as barrel from './barrel.js';
import { passed } from './passed.js';
import { base, joined, paths } from './external.js';
import { renamed, third, fourth, inner } from './barrel.js';
import common, { member, other } from './common.cjs';
const top = 'top', key = 'first', key2 = 'fourth';
let changed = 0;
export const named = (one, two) => [one, first, two, second];
export const defaults = (one, two) => [make(one, two), one];
export const namespace = (one, two) => [one, values.first, two, values.second, values.default(one, two)];
export const namespaceObject = (one, two) => { const { second, ...rest } = values; return [one, second, two, Object.keys(rest).length] };
export const reexported = (one, two) => [one, renamed, two, third(one, two), fourth];
export const reexportedNamespace = (one, two) => [one, inner.first, two, inner.second, typeof inner.raise];
export const liveValue = (one, two) => { const before = live; raise(1); return [one, two, live - before, values.live - before] };
export const commonJs = (one, two) => [one, member(one, two), two, other, common.other, common.member(two, one)];
export const commonJsScopes = (one, two) => [common.blocks(one, two), common.evaluated(one, two)];
export const required = (one, two) => { const it = require('./needed.js'); return [one, it.needed, two, it.default(one)] };
export const opened = async (one, two) => { const it = await import('./needed.js'); return [one, it.needed, two, it.default(one)] };
export const ofTheFile = (one, two) => { changed++; const own = top + one; return [own, two, changed > 0] };
export const shorthand = (one, two) => ({ first, one, second, two, top });
export const classes = (one, two) => {
  class Local { static make(value) { return new Local(value) } constructor(value) { this.value = value } is(other) { return other instanceof Local } }
  return [Local.make(one).is(Local.make(two)), new Counter(1).add(2).value, Counter.made > 0, new (class Named { name2(value) { return Named.length + value } })().name2(one)];
};
export const caught = (one, two) => { try { throw one } catch (error) { let inside = two; var after = error; { let error = 'x'; inside += error } return [error, inside, after] } };
export const caughtParts = (one) => { try { throw { one, more: [one] } } catch ({ one: part, more: [again] }) { let own = part; return [own, again] } };
export const ownScopeOfParameters = (one, two, three = () => one, four = (one2) => [one2, two]) => { var empty; const set = 'set'; return [three(), four(set), empty === undefined, set] };
export function sameNameAsParameter(one, two, three = () => one) { var one; const before = one; one = 'changed'; return [before, one, two, three()] }
export const variableFromBlock = (one, two) => { for (let item of [one, two]) { if (item) { let part = item + '!'; { var found = part } } } return [found, one] };
export const blocksInARow = (one, two) => { const all = []; { const left = one; all.push(() => left) } { const right = two; all.push(() => right) } { let empty; all.push(() => empty === undefined) } return all.map((each) => each()) };
export const loops = (one, two) => { const all = []; for (let i = 0; i < 2; i++) { const kept = i; all.push(() => [i, kept, one]) } for (const key in { a: 1, b: 2 }) all.push(() => key + two); return all.map((each) => each()) };
export const switched = (one, two) => { switch (one) { case 'p1': { let two = 'inner'; return [two, first] } default: { let other2 = two; return other2 } } };
export const recursive = (one) => (function count(left, sum) { return left ? count(left - 1, sum + left) : [sum, one] })(4, 0);
export const destructured = (one, two, { length } = [one, two], [head, ...tail] = 'abc') => { const { first: mine = first, [two]: missing = second } = {}; return [one, length, head, tail, mine, missing] };
export const spread = (one, ...rest) => [Math.max(...rest.map((each) => each.length)), [...rest, one, first], { ...{ one }, second }];
export const templates = (one, two) => \`\${one}\${first}\${((tag, part) => tag[0] + part + second)\`x\${two}\`}\`;
export async function awaited(one, two) { const got = await Promise.all([one, two].map(async (each) => (await each) + first)); for await (const item of (async function* (from) { yield from + second; yield* [one] })(two)) got.push(item); return got }
export const generated = (one, two) => [...(function* (from) { const before = first; const sent = yield from; yield [before, sent === undefined, two] })(one)];
export const globals = (one, two) => [typeof Object, Array.isArray([one]), JSON.stringify({ two }), new Map([[one, two]]).size];
export const manyVariables = (one) => { ${Array.from({ length: 70 }, (_, i) => `let v${i} = ${i}`).join(';')}; const add = (left, right) => left + right + first.length; return [${Array.from({ length: 70 }, (_, i) => `v${i}`).join('+')}, add(v0, v69), one] };
${ALL_LETTERS}
export const accessors = (one, two) => { const it = { get value() { return one + first }, set value(next) { changed = next + second }, [two](part) { return part + top } }; it.value = two; return [it.value, changed, it[two](one)] };`,
};

/** All files here run when somebody asks for them. Then a read calls a function and names the object of the file. */
const WRAPPED: Record<string, string> = {
  'an object behind export * as':
    "import { z } from './star.js'; const read = () => [z.date(), Object(z).time()];",
  'an object behind an exported import':
    "import { z } from './named.js'; const read = () => [z.date(), Object(z).time()];",
  'an object in an object':
    "import * as deep from './deep.js'; const read = () => [deep.inner.z.date(), Object(deep.inner).z.time()];",
  'an object of its own':
    "import * as z from './all.js'; const read = () => [z.date(), Object(z).time()];",
  'a name':
    "import { date } from './all.js'; import other from './all.js'; const read = () => [date(), other()];",
  'names behind export *':
    "import { date as first } from './again.js'; import * as z from './again.js'; const read = () => [first(), z.date(), Object(z).time()];",
  'import() inside':
    "const read = () => import('./all.js').then((all) => [all.date(), all.time()]);",
  'require() inside':
    "const read = () => [require('./all.js').date(), require('./star.js').z.time(), require('./old.cjs').date()];",
  'names of a CommonJS file':
    "import { date } from './old-again.js'; import * as z from './old-again.js'; import old from './old.cjs'; const read = () => [date(), z.time(), Object(z).date(), old.date()];",
};

describe('names of variables inside of functions', () => {
  let dir = '';
  let native = '';
  let cleanup: () => Promise<void>;
  beforeAll(async () => {
    ({ dir, cleanup } = await createFixture(FILES));
    native = (await runNode(join(dir, 'native.js'))).stdout;
    expect(Object.keys(JSON.parse(native)).length).toBeGreaterThan(25);
  });
  afterAll(() => cleanup());

  for (const [name, ...args] of [
    ['one file', '--format=esm', '--target=es2022'],
    ['one file, ES2015', '--format=esm', '--target=es2015'],
    ['one file, ES5', '--format=esm', '--target=es5'],
    ['chunks', '--format=esm', '--target=es2022', '--splitting'],
    ['chunks, ES5', '--format=esm', '--target=es5', '--splitting'],
    ['each file on its own', '--format=esm', '--target=es2022', '--preserve-modules'],
    ['names only', '--format=esm', '--target=es2022', '--splitting', 'names'],
  ])
    test(`${name} does the same as the source`, async () => {
      const out = join(dir, `out-${name.replace(/\W/g, '-')}`);
      const built = await runZntc([
        '--bundle',
        join(dir, 'entry.js'),
        '--platform=node',
        ...(args.some((arg) => /^--(splitting|preserve)/.test(arg))
          ? ['--outdir', out]
          : ['-o', join(out, 'entry.js')]),
        ...(args.at(-1) === 'names' ? ['--minify-identifiers'] : ['--minify']),
        ...args.filter((arg) => arg !== 'names'),
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      writeFileSync(join(out, 'package.json'), '{"type":"module"}');
      const { stdout } = await runNode(join(out, 'entry.js'));
      expect(JSON.parse(stdout)).toEqual(JSON.parse(native));
    });

  test.each(Object.keys(WRAPPED))('a parameter does not hide %s', async (name) => {
    const letters = PARAMETERS.map((_, index) => index);
    const folder = join(dir, 'wrapped-' + name.replace(/\W/g, '-'));
    const sources: Record<string, string> = {
      'package.json': '{"type":"module"}',
      'all.js':
        "export const date = () => 'date'; export const time = () => 'time'; export default () => 'default';",
      'star.js': "export * as z from './all.js';",
      'named.js': "import * as z from './all.js'; export { z };",
      'deep.js': "export * as inner from './star.js';",
      'again.js': "export * from './all.js';",
      'old.cjs': "exports.date = () => 'old date'; exports.time = () => 'old time';",
      'old-again.js': "export * from './old.cjs';",
      'entry.js': `${WRAPPED[name]
        .replace('() =>', `(${PARAMETERS}) => ((made) => [made, ${PARAMETERS.join('+')}])(`)
        .replace(/;$/, ');')}
import('./all.js').then(async (all) => { const [made, sum] = read(${letters}); console.log(typeof all.date, String(await made), sum); });`,
    };
    for (const [file, text] of Object.entries(sources)) await Bun.write(join(folder, file), text);
    await Bun.write(
      join(folder, 'native.js'),
      "import { createRequire } from 'node:module'; globalThis.require = createRequire(import.meta.url); await import('./entry.js');",
    );
    const expected = (await runNode(join(folder, 'native.js'))).stdout;
    for (const args of [
      ['--format=cjs'],
      ['--format=iife', '--target=es5'],
      ['--platform=react-native'],
    ]) {
      const out = join(folder, 'out.cjs');
      const built = await runZntc([
        '--bundle',
        join(folder, 'entry.js'),
        '--minify',
        ...args,
        '-o',
        out,
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      expect((await runNode(out)).stdout, args.join(' ')).toBe(expected);
    }
  });
});
