// A loop whose closures keep its variables gets a function for its body where `let` becomes `var`.
// `this`, `arguments`, `new.target` and `super` in the body are still those of the function around the loop.
import { expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

const LOOPS: Record<string, (body: string) => string> = {
  for: (body) => `for (let x = 0; x < 2; x++) { ${body} }`,
  of: (body) => `for (const x of [0, 1]) { ${body} }`,
  in: (body) => `for (const x in { a: 1, b: 2 }) { ${body} }`,
  while: (body) => `let i = 0; while (i < 2) { const x = i++; ${body} }`,
  do: (body) => `let i = 0; do { const x = i++; ${body} } while (i < 2);`,
  nested: (body) =>
    `outer: for (let y = 0; y < 2; y++) { late.push(() => y); for (const x of [0, 1]) { if (x && y) continue outer; ${body} } }`,
};
const target = "new.target === undefined ? 'none' : new.target === Made";
const KEEP = 'late.push(() => x);';
const PLAIN = `out.push(this === undefined ? 'none' : this.k, arguments[0], arguments.length, ${target}); ${KEEP}`;
const METHOD = `out.push(this.k, arguments[0], super.s, ${target}); ${KEEP}`;
const FUNCTIONS: Record<string, (loop: (body: string) => string) => string> = {
  declaration: (loop) =>
    `function Made() { ${loop(PLAIN)} } Made.call({ k: 'K' }, 7, 8); new Made(9);`,
  'function with a default': (loop) =>
    `const Made = function Made(p, q = 5) { ${loop(PLAIN)} out.push(p, q); }; Made.call({ k: 'K' }, 7); new Made(9, 1);`,
  arrow: (loop) =>
    `function Made() { const run = (...rest) => { ${loop(PLAIN)} return rest.length; }; out.push(run(1)); } Made.call({ k: 'K' }, 7, 8); new Made(9);`,
  generator: (loop) =>
    `let Made; function* run() { ${loop('yield 1; ' + PLAIN)} } for (const x of run.call({ k: 'K' }, 7, 8)) out.push(x);`,
  'async function': (loop) =>
    `let Made; async function run() { ${loop('await 1; ' + PLAIN)} } wait.push(run.call({ k: 'K' }, 7, 8));`,
  'async arrow': (loop) =>
    `function Made() { return (async () => { ${loop('await 1; ' + PLAIN)} })(); } wait.push(Made.call({ k: 'K' }, 7, 8));`,
  'object methods': (loop) =>
    `let Made; const o = { __proto__: { s: 'S' }, k: 'O', m() { ${loop(METHOD)} }, get g() { ${loop(METHOD)} return 1; }, *y() { ${loop('yield 1; ' + METHOD)} }, async a() { ${loop('await 1; ' + METHOD)} } };
     o.m(7, 8); out.push(o.g); for (const x of o.y(7)) out.push(x); wait.push(o.a(7));`,
  'class methods': (loop) =>
    `let Made; class Base { get s() { return 'S' + this.k; } static s = 'static'; } class Derived extends Base { k = 'D'; m() { ${loop(METHOD)} } static t() { ${loop(`out.push(this === Derived, super.s, arguments[0]); ${KEEP}`)} }
     *y() { ${loop('yield 1; ' + METHOD)} } async a() { ${loop('await 1; ' + METHOD)} } #p() { ${loop(METHOD)} } p() { this.#p(...arguments); } }
     const d = new Derived(); d.m(7); Derived.t(5); for (const x of d.y(7)) out.push(x); wait.push(d.a(7)); d.p(6);`,
  constructors: (loop) =>
    `class Base { constructor(k) { this.k = k; } get s() { return 'S'; } } class Made extends Base { constructor() { const early = []; { ${loop(`early.push(arguments[0], new.target === Made); ${KEEP}`)} } super('C'); out.push(...early); { ${loop(METHOD)} } } } new Made(7, 8);`,
  fields: (loop) =>
    `class Made { k = 'F'; run = () => { ${loop(`out.push(this.k, new.target); ${KEEP}`)} }; plain = function () { ${loop(PLAIN)} }; static { ${loop(`out.push(this === Made, new.target); ${KEEP}`)} } } const f = new Made(); f.run(); f.plain(7);`,
};

test.each([
  ['ES5', ['--target=es5']],
  ['ES5, minified', ['--target=es5', '--minify']],
  ['Safari 10', ['--target=safari10']],
  ['Chrome 45', ['--target=chrome45']],
  ['React Native', ['--platform=react-native']],
  ['React Native 0.84', ['--platform=react-native', '--rn-version=0.84']],
])('the functions of loops use the values around the loop: %s', async (_name, args) => {
  const files: Record<string, string> = {
    'top.cjs': `const late = [], out = []; for (let x = 0; x < 2; x++) { out.push(arguments[1] === require, this === module.exports); ${KEEP} } module.exports = [...out, ...late.map((f) => f())];`,
  };
  const names: string[] = [];
  for (const [loop, write] of Object.entries(LOOPS)) {
    for (const [name, make] of Object.entries(FUNCTIONS)) {
      const file = `./case${names.length}.js`;
      names.push(`${name}, ${loop}`);
      files[file] =
        `const out = [], late = [], wait = []; ${make(write)}\nexport default Promise.all(wait).then(() => [...out, ...late.map((f) => f())]);`;
    }
  }
  files['entry.js'] =
    `import top from './top.cjs'; ${names.map((_, i) => `import c${i} from './case${i}.js';`).join(' ')}
    const names = ${JSON.stringify(names)};
    Promise.all([${names.map((_, i) => `c${i}`).join()}]).then((all) => {
      console.log('top', top.join()); all.forEach((values, i) => console.log(names[i] + ':', values.map(String).join())); });`;
  files['package.json'] = '{ "type": "module" }';
  const fixture = await createFixture(files);
  try {
    const run = (file: string) => {
      const child = spawnSync('node', [join(fixture.dir, file)], { encoding: 'utf8' });
      return child.stderr + child.stdout;
    };
    const flags = ['--bundle', 'entry.js', '--format=iife', ...args, '-o', 'out.cjs'];
    const built = await runZntcInDir(fixture.dir, flags);
    expect(built.exitCode, built.stderr).toBe(0);
    const expected = run('entry.js').split('\n');
    expect(expected).toHaveLength(names.length + 2);
    expect(expected).toContain(
      'declaration, for: K,7,2,none,K,7,2,none,undefined,9,1,true,undefined,9,1,true,0,1,0,1',
    );
    expect(run('out.cjs').split('\n')).toEqual(expected);
  } finally {
    await fixture.cleanup();
  }
});
