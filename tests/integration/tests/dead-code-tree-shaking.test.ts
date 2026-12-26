import { describe, expect, test } from 'bun:test';
import { createFixture, runNode, runZntcInDir } from './helpers';
import { join } from 'node:path';
import { readFileSync } from 'node:fs';

// What stands in code that never runs must not keep anything else. With `--minify` one form that the
// compiler could not account for used to switch the folds off for the whole file, silently.
const DEV = 'process.env.NODE_ENV !== "production"';
const inDeadBranch: Record<string, string> = {
  assignment: 'kept.more = 1;',
  'arrow function': 'kept.more = (t) => t;',
  'arrow function with a default': 'kept.more = (t = kept) => t;',
  'arrow function with patterns': 'kept.more = ({ a, b: [c] }, ...d) => [a, c, d];',
  'nested arrow functions': 'kept.more = (t) => (u) => t + u;',
  'async arrow function': 'kept.more = async (t) => { await t; };',
  function: 'kept.more = function (t = 1) { return arguments.length + t; };',
  'named function': 'kept.more = function self(t = self) { return self(t); };',
  'function declaration': 'function g(a = 1) { return g(a); } kept.more = g;',
  generator: 'kept.more = function* (t) { yield t; };',
  class: 'class C { static own = C; m() { return C; } } kept.more = C;',
  'class that extends': 'class C extends Array { constructor(n) { super(n); } } kept.more = C;',
  'class expression': 'kept.more = class C { m(a) { return [a, C]; } };',
  'object with methods': 'kept.more = { m(a) { return a; }, get x() { return 1; } };',
  'try and catch': 'try { kept.a(); } catch (e) { kept.b = () => e; }',
  loops: 'for (const k of [1]) kept[k] = () => k; for (let i = 0; i < 2; i++) kept[i] = i;',
  switch: 'switch (kept.a) { case 1: { let q = 1; kept.b = () => q; } }',
  destructuring: 'const { a, b: [c] = [] } = kept; kept.d = a + c;',
  'if and else': 'if (kept.x) { kept.y = (t) => t; } else { kept.z = (t) => t; }',
};
const lib = (statement: string) => `
  function heavy() { return 'HEAVY'; }
  const kept = { get: () => heavy() };
  export const used = () => 'USED';
  ${statement}`;

async function build(files: Record<string, string>, flags: string[]) {
  const { dir, cleanup } = await createFixture({
    'package.json': '{"type":"module","sideEffects":false}',
    'main.js': "import { used } from './lib.js'; console.log(used());",
    ...files,
  });
  try {
    const args = ['--bundle', 'main.js', '--format=esm', '-o', 'out.js'];
    const define = '--define:process.env.NODE_ENV="production"';
    const built = await runZntcInDir(dir, [...args, define, ...flags]);
    expect(built.exitCode, built.stderr).toBe(0);
    const { stdout } = await runNode(join(dir, 'out.js'));
    return { code: readFileSync(join(dir, 'out.js'), 'utf8'), stdout: stdout.trim() };
  } finally {
    await cleanup();
  }
}

for (const flags of [['--minify'], []]) {
  const how = flags.join(' ') || 'not minified';
  describe(`dead code keeps nothing: ${how}`, () => {
    for (const [name, body] of Object.entries(inDeadBranch)) {
      test.concurrent(`${name} in a dead branch`, async () => {
        // The second branch shows that the folds of the file were not given up.
        const text = lib(`if (${DEV}) { ${body} } if (${DEV}) { kept.second = 1; }`);
        const { code, stdout } = await build({ 'lib.js': text }, flags);
        expect(stdout).toBe('USED');
        expect(code).not.toContain('HEAVY');
      });
    }

    const elsewhere: Record<string, string> = {
      'behind &&': `${DEV} && (kept.more = (t) => t);`,
      'behind && in parentheses': `(${DEV}) && (kept.more = (t) => t);`,
      'behind a condition': `export const other = ${DEV} ? (t) => kept[t] : 0;`,
      'in the else': `if (!(${DEV})) {} else { kept.more = (t) => t; }`,
      'in a loop that never starts': `while (${DEV}) { kept.more = (t) => t; }`,
    };
    for (const [name, text] of Object.entries(elsewhere)) {
      test.concurrent(`an arrow function ${name}`, async () => {
        const { code, stdout } = await build({ 'lib.js': lib(text) }, flags);
        expect(stdout).toBe('USED');
        expect(code).not.toContain('HEAVY');
      });
    }

    const behind: Record<string, string> = {
      return: "return 'USED'; warn();",
      'return in a branch that is taken': `if (!(${DEV})) return 'USED'; warn();`,
      'return in both branches': "if (globalThis.x) return 'x'; else return 'USED'; warn();",
      'return in a block': "{ return 'USED'; } warn();",
      throw: "try { throw 'USED'; warn(); } catch (e) { return e; }",
      break: "for (;;) { break; warn(); } return 'USED';",
      continue: "for (const x of [1]) { continue; warn(x); } return 'USED';",
      'return in a case': "switch (1) { case 1: return 'USED'; warn(); }",
      'declarations that nothing else names':
        "return 'USED'; const a = warn(); class B { m() { return a; } } let c = B;",
    };
    for (const [name, body] of Object.entries(behind)) {
      test.concurrent(`code behind ${name}`, async () => {
        const text = `function heavy() { return 'HEAVY'; } function warn() { return heavy(); }
          export const used = () => { ${body} };`;
        const { code, stdout } = await build({ 'lib.js': text }, flags);
        expect(stdout).toBe('USED');
        expect(code).not.toContain('HEAVY');
      });
    }
  });

  describe(`code that never runs still declares: ${how}`, () => {
    const cases: Record<string, [body: string, result: string]> = {
      'a function': ['return late(); function late() { return "late"; }', 'late'],
      'functions that name each other': [
        'return one(2); var x = 1; function one(n) { return n ? two(n - 1) : typeof x; } function two(n) { return one(n); }',
        'undefined',
      ],
      'a variable': ['v = 1; return typeof v + (() => v)(); var v = 2;', 'number1'],
      'a variable in a nested statement': ['v = 1; return v; for (var v of []) {}', '1'],
      'a variable of an outer function': [
        'var v = "outer"; return (() => { try { return String(v); } finally {} if (v) { var v = 1; } })();',
        'undefined',
      ],
      'a constant that is not reached': [
        'const f = () => { try { return x; } catch (e) { return e.name; } }; { const x = "outer"; } return f(); const x = 1;',
        'ReferenceError',
      ],
      'a class that is not reached': [
        'const f = () => { try { return new C(); } catch (e) { return e.name; } }; return f(); class C {}',
        'ReferenceError',
      ],
      'a label': ['a: { for (;;) { break a; } return "no"; } return "behind";', 'behind'],
      'a branch that can go on': ['if (globalThis.x) { return "x"; } return "goes on";', 'goes on'],
      'a loop that can go on': [
        'for (const x of [1, 2]) { if (x < 2) continue; return "second"; }',
        'second',
      ],
      'a case that falls through': [
        'switch (1) { case 1: break; case 2: return "no"; } return "after";',
        'after',
      ],
      finally: ['try { return "try"; } finally { globalThis.done = 1; } return "no";', 'try'],
    };
    for (const [name, [body, result]] of Object.entries(cases)) {
      test.concurrent(name, async () => {
        const text = `export const used = () => { ${body} };`;
        const { stdout } = await build({ 'lib.js': text }, flags);
        expect(stdout).toBe(result);
      });
    }
  });
}
