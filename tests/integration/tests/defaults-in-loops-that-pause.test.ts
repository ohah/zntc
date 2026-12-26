import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// `await`·`yield` 가 있는 반복문의 본문은 변수를 닫는 함수가 있으면 따로 함수가 된다. 그 안의 화살표 함수 `(b = x) => b` 의 매개변수는
// 대입식으로 읽혔다가 매개변수가 된 것이라, 본문을 옮길 때 쓰기 참조로 세면 안 된다.
const loops: Record<string, (body: string) => string> = {
  'for-of': (body) => `for (const x of [1, 2]) { ${body} }`,
  for: (body) => `for (let x = 1; x < 4; x++) { ${body} x++; }`,
  'for-in': (body) => `for (const x in { a: 1, b: 2 }) { ${body} }`,
  while: (body) => `let i = 0; while (i++ < 2) { const x = i; ${body} }`,
  nested: (body) => `for (const y of [1]) for (const x of [y, 2]) { ${body} }`,
  'for-await': (body) => `for await (const x of [1, 2]) { ${body} }`,
};
const functions = {
  default: '(b = x) => b',
  constant: '(b = 1) => b + x',
  'of another': '(b = x, c = b) => b + c',
  'behind another': '(a, b = x) => b',
  nested: '(b = x) => (c = b) => c + x',
  written: '(b = x) => { b = b + 1; return b; }',
  pattern: '([b] = [x], { c = x } = {}) => b + c',
  'same name': '(x = 5) => x',
  called: '((b = x) => b)(5)',
};
const kinds: Record<string, (body: (pause: string) => string) => string> = {
  async: (body) => `await (async () => { ${body('await 1;')} })();`,
  generator: (body) => `for (const step of (function* () { ${body('yield 1;')} })());`,
  'async generator': (body) =>
    `for await (const step of (async function* () { ${body('yield await 1;')} })());`,
};
const source = `const run = async (name, program) => {
  const list = [];
  await program(list);
  const value = (item) => (typeof item === 'function' ? value(item()) : item);
  console.log(name, list.map(value).join());
};
${Object.entries(kinds)
  .flatMap(([kind, wrap]) =>
    Object.entries(loops)
      .filter(([loop]) => kind !== 'generator' || loop !== 'for-await')
      .map(([loop, make]) => {
        const all = Object.values(functions)
          .map((code) => `list.push(${code});`)
          .join(' ');
        const program = wrap(
          (pause) =>
            make(`${pause} ${all}`) + make(`${all} ${pause}`).replace('let i = 0;', 'i = 0;'),
        );
        return `await run('${kind}, ${loop}', async (list) => { ${program} });`;
      }),
  )
  .join('\n')}
export {};`;

describe('defaults in loops that pause', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  test.each(
    ['--platform=react-native', '--target=es5', '--target=chrome45', '--target=es2015'].flatMap(
      (target) => [[target], [target, '--minify']],
    ),
  )('%s %s', async (...args) => {
    const fixture = await createFixture({ 'entry.mjs': source });
    cleanup = fixture.cleanup;
    const entry = join(fixture.dir, 'entry.mjs');
    const out = join(fixture.dir, 'out.cjs');
    const built = await runZntc([
      '--bundle',
      entry,
      '--format=iife',
      '-o',
      out,
      ...args.filter(Boolean),
    ]);
    expect(built.exitCode, built.stderr).toBe(0);
    const ran = await runNode(out);
    expect(ran.stdout, ran.stderr).toBe((await runNode(entry)).stdout);
  });
});
