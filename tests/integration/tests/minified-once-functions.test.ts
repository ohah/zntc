import { expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';
import { SourceMap } from 'node:module';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

async function compare(source: string, args = ['--minify-syntax', '--minify-whitespace']) {
  const { dir, cleanup } = await createFixture({ 'input.mjs': source });
  try {
    const input = join(dir, 'input.mjs');
    const out = join(dir, 'out.mjs');
    const built = await runZntc([
      input,
      '--bundle',
      '--format=esm',
      '--platform=browser',
      ...args,
      '--sourcemap',
      '-o',
      out,
    ]);
    expect(built.exitCode, built.stderr).toBe(0);
    const native = await runNode(input);
    const ran = await runNode(out);
    expect(native.stderr).toBe('');
    expect(ran.stderr).toBe('');
    expect(ran.stdout).toBe(native.stdout);
    return {
      code: readFileSync(out, 'utf8'),
      map: new SourceMap(JSON.parse(readFileSync(out + '.map', 'utf8'))),
    };
  } finally {
    await cleanup();
  }
}

const closed = `
const slashes = day => day.slice(5).replace("-", "marker-body");
function sum(rows) { return rows.reduce((a, item) => a + item.amount, 0); }
function triple(x) { return x * 3 }
export function show(rows) {
  let n = 1;
  console.log(slashes("marker-arg"), sum(rows), triple(n++ + 3) ** 2, n);
}
show([{amount: 1},{amount: 2}]);
`;

test('closed single-use helpers retain the source locations of the argument and body', async () => {
  for (const args of [undefined, ['--minify']]) {
    const { code, map } = await compare(closed, args);
    expect(code).not.toContain('slashes');
    expect(code.match(/function /g)).toHaveLength(1);
    expect(code).toContain('.reduce(');
    expect(code).toContain('.replace(');
    const marks = [];
    for (const [line, text] of code.split('\n').entries()) {
      for (const match of text.matchAll(/"marker-[a-z]+"/g)) {
        const { originalLine, originalColumn } = map.findEntry(line, match.index);
        expect(closed.split('\n')[originalLine].slice(originalColumn)).toStartWith(match[0]);
        marks.push(match[0]);
      }
    }
    expect(marks).toEqual(['"marker-arg"', '"marker-body"']);
  }
  const { code } = await compare(closed, [
    '--minify-syntax',
    '--minify-whitespace',
    '--keep-names',
  ]);
  expect(code).toContain('function sum(');
});

test('a returned property is still a value under call, delete, and tag', async () => {
  const { code } = await compare(`
function pickMethod(o) { return o.method }
function pickTag(o) { return o.tag }
function pickKey(o) { return o.stillHere }
const obj = {method() { return this === undefined }, tag() { return this === undefined }, stillHere: 1 };
export const result = [pickMethod(obj)(), pickTag(obj)\`a\`, delete pickKey(obj), obj.stillHere];
console.log(result);
`);
  expect(code).not.toContain('function pick');
});

test('preserve multiple reads, extra arguments, captures, defaults, and escaping functions', async () => {
  const { code } = await compare(`
function twice(x) { return x + x }
function extra(x) { return x * 3 }
function defaults(x = 4) { return x * 3 }
function capture(xs) { return xs.reduce((a, b) => a + unit, 0) }
function invoke(fn) { return fn() }
function escape(x) { return x + 3 }
function repeated(x) { return x + 2 }
function spread(x) { return x + 1 }
let counter = 0, unit = 2;
const receiver = { method() { return this === undefined } };
export {escape as external};
export function show(unit) {
  console.log(twice(++counter), extra(1, ++counter), defaults(undefined), counter, capture([1,2]), invoke(receiver.method), escape(2), repeated(2), repeated(3), spread(...[3]));
}
show(8);
`);
  for (const name of [
    'twice',
    'extra',
    'defaults',
    'capture',
    'invoke',
    'escape',
    'repeated',
    'spread',
  ])
    expect(code).toContain('function ' + name + '(');
});

test('direct eval and an early call before an arrow declaration keep the original bindings', async () => {
  const { code } = await compare(`
function named(x) { return x + 1 }
export const n = named(3);
console.log(n,eval('named(9)'));
`);
  expect(code).toContain('function named(');
  const early = await compare(`
export function run(x) { return late(x); }
try { run(2); } catch { console.log('early'); }
const late = x => x + 1;
console.log(run(5));
`);
  expect(early.code).toContain('late=');
});
