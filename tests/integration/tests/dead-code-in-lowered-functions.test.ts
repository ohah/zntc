import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// 실행되지 않는 코드는 `--minify` 없이도 접히고, 함께 접히는 쓰지 않는 변수는 함수가 바뀌면서 이름을 새로 받은 것일 수 있다.
const functions: Record<string, (body: string) => string> = {
  'async function': (body) => `async function f(x) { ${body} } return f(1);`,
  'async arrow function': (body) => `return (async (x) => { ${body} })(1);`,
  'after an await': (body) => `return (async (p) => { let x = await p; ${body} })(1);`,
  generator: (body) => `return (function* (x) { ${body} })(1).next().value;`,
  'async generator': (body) =>
    `return (async function* (x) { ${body} })(1).next().then((step) => step.value);`,
  'async method': (body) => `return { async m(x) { ${body} } }.m(1);`,
  'method of a class': (body) => `return new (class { async m(x) { ${body} } })().m(1);`,
  field: (body) => `return new (class { m = async (x) => { ${body} }; })().m(1);`,
  'static block': (body) =>
    `let r; class C { static { r = (async (x) => { ${body} })(1); } } return r;`,
  'for await': (body) => `return (async () => { for await (let x of [1]) { ${body} } })();`,
  'function in an async function': (body) =>
    `return (async () => { const v = 1; await 0; return (function (x) { ${body} })(1); })();`,
};
const unused = {
  nothing: '',
  constant: 'const u = 1;',
  let: 'let u;',
  function: 'function u() { return x; }',
  class: 'class U { m() { return x; } }',
  'next to a used one': 'const u = 1, v = x; x += v;',
  'only used in dead code': 'const dead = 5;',
};
const code = {
  if: 'if (false) missing(typeof dead);',
  'replaced name': "if (DEVELOPMENT) { console.warn('development', x); }",
  block:
    'if (false) { const d = 1; let e = d; var h = () => e; missing(h, class { m() { return x; } }); }',
  or: 'true || missing();',
  nullish: "'s' ?? missing(x);",
  conditional: 'x += true ? 1 : missing();',
  loop: 'while (false) missing(); for (const i of [1]) { x += i; continue; missing(i); }',
  switch: 'switch (x) { case 1: x++; break; missing(); }',
  try: 'try { throw 1; missing(); } catch { x++; }',
  return: 'if (x) return x + 5;',
};
const source = `globalThis.DEVELOPMENT = false;
const show = async (name, run) => console.log(name, await run());
${Object.entries(functions)
  .flatMap(([name, make]) =>
    Object.entries(unused).flatMap(([variable, declaration]) =>
      Object.entries(code).map(
        ([kind, dead]) =>
          `await show('${name}, ${variable}, ${kind}', () => { ${make(`${declaration} ${dead} return x;`)} });`,
      ),
    ),
  )
  .join('\n')}
export {};`;

describe('dead code in lowered functions', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  const targets = ['es2015', 'es2016', 'es2017', 'es2021', 'es5'].map((year) => `--target=${year}`);
  test.each(
    [...targets, '--platform=react-native'].flatMap((target) => [[target], [target, '--minify']]),
  )('%s %s', async (...args) => {
    const fixture = await createFixture({ 'entry.mjs': source });
    cleanup = fixture.cleanup;
    const entry = join(fixture.dir, 'entry.mjs');
    const out = join(fixture.dir, 'out.cjs');
    const built = await runZntc([
      '--bundle',
      entry,
      '--format=iife',
      '--define:DEVELOPMENT=false',
      '-o',
      out,
      ...args.filter(Boolean),
    ]);
    expect(built.exitCode, built.stderr).toBe(0);
    const ran = await runNode(out);
    expect(ran.stdout, ran.stderr).toBe((await runNode(entry)).stdout);
  });
});
