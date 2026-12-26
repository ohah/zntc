import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// `super` 를 낮춘 메서드는 자기 객체를 변수에서 읽는다. 객체 값에 `await`·`yield` 가 있으면 그 변수가 함수로 감싸이지 못하므로,
// 멈춘 뒤에도 남아 있어야 하고 반복문에서는 회차마다 따로여야 한다.
const literals: Record<string, (pause: (value: string) => string) => string> = {
  'spread in front': (pause) =>
    `{ ...{ a: ${pause('x')} }, __proto__: { v: x }, get g() { return super.v; } }`,
  'method in front': (pause) =>
    `{ __proto__: { v: x }, m() { return [super.v, this.w]; }, w: ${pause('x')}, ...{ z: 1 } }`,
  'async method': (pause) =>
    `{ __proto__: { v: x }, w: ${pause('x')}, async m() { return super.v; } }`,
  key: (pause) =>
    `{ __proto__: { v: x }, m() { return super.v; }, [${pause("'k'")}]: 1, get g() { return super.v; } }`,
  nested: (pause) =>
    `{ __proto__: { v: x }, m() { return super.v; }, inner: { ...{ b: ${pause('1')} }, __proto__: { v: 'i' + x }, m() { return super.v; } } }`,
  written: (pause) =>
    `{ ...{ a: ${pause('x')} }, __proto__: { v: x }, m() { super.v = 'own'; return [super.v, this.v]; } }`,
};
const places: Record<string, (statement: string) => string> = {
  'no loop': (statement) => `const x = 7; ${statement}`,
  'for-of': (statement) => `for (const x of [0, 1, 2]) { ${statement} }`,
  'for-of without a block': (statement) => `for (const x of [0, 1, 2]) ${statement}`,
  'for-in': (statement) => `for (const x in { a: 1, b: 2 }) { ${statement} }`,
  for: (statement) => `for (let x = 0; x < 3; x++) { ${statement} }`,
  'for with var': (statement) => `for (var x = 0; x < 3; x++) ${statement}`,
  while: (statement) => `let x = -1; while (++x < 3) { ${statement} }`,
  do: (statement) => `let x = 0; do ${statement} while (++x < 3);`,
  'nested loops': (statement) =>
    `outer: for (const y of [0, 1]) for (const x of [y, 5]) { ${statement} if (x) continue outer; }`,
  switch: (statement) =>
    `for (const x of [0, 1]) switch (x) { case 0: ${statement} break; default: ${statement} }`,
  'names of the user': (statement) =>
    `for (const x of [0, 1]) { let _obj = x; let _a = x; ${statement} list.push(() => [_obj, _a]); }`,
};
const kinds: Record<string, [(value: string) => string, (body: string) => string]> = {
  async: [(value) => `await ${value}`, (body) => `await (async () => { ${body} })();`],
  generator: [
    (value) => `yield ${value}`,
    (body) =>
      `{ const steps = (function* () { ${body} })(); let step = steps.next(); while (!step.done) step = steps.next(step.value); }`,
  ],
  'async generator': [
    (value) => `yield ${value}`,
    (body) =>
      `{ const steps = (async function* () { ${body} })(); let step = await steps.next(); while (!step.done) step = await steps.next(step.value); }`,
  ],
};
const programs = Object.entries(kinds).flatMap(([kind, [pause, wrap]]) =>
  Object.entries({
    ...places,
    ...(kind === 'generator'
      ? {}
      : { 'for-await': (statement: string) => `for await (const x of [0, 1]) ${statement}` }),
  }).flatMap(([place, make]) =>
    Object.entries(literals).map(
      ([name, literal]) =>
        `await run('${kind}, ${place}, ${name}', async (list) => { ${wrap(make(`list.push(${literal(pause)});`))} });`,
    ),
  ),
);
const source = `const look = async (item) => {
  if (typeof item === 'function') return item();
  const seen = {};
  for (const key in item) {
    const value = item[key];
    seen[key] = await (typeof value === 'function' ? value.call(item) : key === 'inner' ? look(value) : value);
  }
  return seen;
};
const run = async (name, program) => {
  const list = [];
  await program(list);
  const seen = [];
  for (const item of list) seen.push(await look(item));
  console.log(name, JSON.stringify(seen));
};
(async () => {
${programs.join('\n')}
})();`;

describe('super of objects that await', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  test.each(
    ['es5', 'chrome45', 'es2015', 'es2017', 'react-native'].flatMap((target) => [
      [target, ''],
      [target, '--minify'],
    ]),
  )('%s %s', async (target, minify) => {
    const fixture = await createFixture({ 'entry.cjs': source });
    cleanup = fixture.cleanup;
    const entry = join(fixture.dir, 'entry.cjs');
    const out = join(fixture.dir, 'out.cjs');
    const platform = target === 'react-native' ? '--platform=react-native' : `--target=${target}`;
    const built = await runZntc([
      '--bundle',
      entry,
      '--format=iife',
      platform,
      '-o',
      out,
      ...(minify ? [minify] : []),
    ]);
    expect(built.exitCode, built.stderr).toBe(0);
    const ran = await runNode(out);
    expect(ran.stdout, ran.stderr).toBe((await runNode(entry)).stdout);
  });
});
