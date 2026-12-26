// A loop whose closures keep its variables gets a function for its body, because `let` and `const` become
// `var`. When the body has `yield`, that function is a generator, and the loop runs it with `yield*`.
import { describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

const LOOPS: Record<string, (body: string) => string> = {
  for: (body) => `for (let x = 0; x < 3; x++) { ${body} }`,
  while: (body) => `let i = 0; while (i < 3) { const x = i++; ${body} }`,
  do: (body) => `let i = 0; do { const x = i++; ${body} } while (i < 3);`,
  in: (body) => `for (const x in { 0: 1, 1: 1, 2: 1 }) { ${body} }`,
  of: (body) => `for (const x of [0, 1, 2]) { ${body} }`,
  pattern: (body) => `for (const [x] of [[0], [1], [2]]) { ${body} }`,
};
const ASYNC_LOOPS: typeof LOOPS = {
  ...LOOPS,
  await: (body) => `for await (const x of [0, Promise.resolve(1), 2]) { ${body} }`,
};
const STOPS = {
  yield: 'const got = yield x;',
  delegate: 'const got = yield* inner(x);',
  twice: 'let got = (yield x) + (yield "again"); got += "!";',
  try: 'let got; try { got = yield x; } finally { seen.push("finally" + x); }',
  temporary:
    'const got = yield x; keep.push({ __proto__: { read() { return x; } }, read() { return super.read(); } });',
};
const ASYNC_STOPS = {
  ...STOPS,
  both: 'const got = (await x) + (yield await x);',
  rejected: 'let got; try { yield Promise.reject(x); } catch (error) { got = "caught" + error; }',
};
const EXITS = {
  end: '',
  break: 'if (x == 1) break;',
  continue: 'if (x == 1) continue; seen.push("after" + x);',
  return: 'if (x == 1) return [x, got];',
  outer: 'if (x == 1) continue outer;',
  leave: 'if (x == 1) break outer;',
};

const program: string[] = [
  `const results = [];
  function* inner(x) { const a = yield x; return a + 'inner'; }
  async function drive(name, start) {
    const read = [], keep = [], seen = [], owner = { start }, values = []; let turn = 0;
    try {
      const it = owner.start(read, keep, seen, owner);
      for (let step = await it.next(); ; step = await it.next('v' + turn++)) { values.push(step.value); if (step.done) break; }
    } catch (error) { values.push('threw ' + error); }
    results.push(name + ' ' + JSON.stringify([values, read.map((f) => f()), keep.map((o) => o.read()), seen]));
  }`,
];
for (const async of [false, true]) {
  for (const [loop, write] of Object.entries(async ? ASYNC_LOOPS : LOOPS)) {
    for (const [stop, text] of Object.entries(async ? ASYNC_STOPS : STOPS)) {
      for (const [exit, leave] of Object.entries(EXITS)) {
        const start = `${async ? 'async ' : ''}function* (read, keep, seen, owner)`;
        const body = `${text} read.push(() => [x, got, this === owner, arguments.length]); ${leave}`;
        program.push(
          `await drive('${async ? 'async ' : ''}${loop} ${stop} ${exit}', ${start} { outer: for (const o of ['o', 'p']) { ${write(body)} seen.push(o); } return 'end'; });`,
        );
      }
    }
  }
}
// A function declared in a block is a variable of the arrow function, which has an expression for a body by then.
program.push(
  `await drive('function in a loop', async function* () { const run = async (all) => { for (const x of [1, 2]) {
    function made(y = (() => x)()) { return y; } all.push(made()); } return made; }; const all = []; yield (await run(all))(); yield all.join(); });`,
  `await drive('function in a loop that stops', function* () { for (const x of [1, 2]) {
    function made() { return (() => x)(); } yield made(); } yield made(); });`,
  `await drive('key beside a function in a loop', async function* () { const run = async () => { for (const x of [1, 2]) {
    function made() { return x; } } return new (class { ['a' + made()] = 1; })(); }; yield await run(); });`,
);
const source = `${program[0]}\n(async () => {\n${program.slice(1).join('\n')}\nconsole.log(results.join('\\n'));\n})();\n`;

const FORMS: Array<[string, string[]]> = [
  ['React Native', ['--platform=react-native']],
  ['React Native, minified', ['--platform=react-native', '--minify']],
  [
    'an engine with generators, without let',
    ['--platform=browser', '--format=iife', '--target=safari10'],
  ],
  ['ES5', ['--platform=browser', '--format=iife', '--target=es5']],
];

describe('closures in the loops of generators', () => {
  test.each(FORMS)('%s', async (_form, args) => {
    const fixture = await createFixture({ 'entry.js': source });
    try {
      const run = (file: string) => {
        const child = spawnSync('node', [join(fixture.dir, file)], { encoding: 'utf8' });
        return child.stderr + child.stdout;
      };
      const built = await runZntcInDir(fixture.dir, [
        '--bundle',
        'entry.js',
        ...args,
        '-o',
        'out.js',
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      const expected = run('entry.js').split('\n');
      expect(expected.length).toBe(program.length);
      expect(run('out.js').split('\n')).toEqual(expected);
    } finally {
      await fixture.cleanup();
    }
  });
});
