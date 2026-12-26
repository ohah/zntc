import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// `await`·`yield` 가 있는 반복문의 본문은 변수를 닫는 함수가 있으면 따로 함수가 된다. 본문 안 클래스의 부모 식과
// 계산된 키는 클래스 밖, 그 함수에서 실행된다.
const classes = {
  'global base': 'class extends Error {}',
  'base in a namespace': 'class extends globalThis.Error {}',
  'called base': 'class extends Object(Error) {}',
  'local base': 'class extends Own {}',
  'nested base': 'class extends (class extends Error { x = 1; }) {}',
  'own constructor': 'class extends Error { constructor(m) { super(m); this.p = p; } }',
  'global key': 'class { [Symbol.iterator]() { return [p][Symbol.iterator](); } }',
  'computed field': "class { [String('k')] = p; static [String('s')] = Number(p); }",
  'global in a field': 'class { x = Number(p); static y = String(p); }',
  'static block': 'class { static { this.made = Number(p); } }',
  'base and key': 'class extends Error { [Symbol.toStringTag] = String(p); }',
};
const loops: Record<string, (pause: string, body: string) => string> = {
  'for-of': (pause, body) => `for (const p of [1, 2]) { ${pause}; ${body} }`,
  'pause behind': (pause, body) => `for (const p of [1, 2]) { ${body} ${pause}; }`,
  for: (pause, body) => `for (let i = 1; i < 3; i++) { const p = i; ${pause}; ${body} }`,
  'for-in': (pause, body) => `for (const p in { a: 1, b: 2 }) { ${pause}; ${body} }`,
  while: (pause, body) => `let i = 0; while (i++ < 2) { const p = i; ${pause}; ${body} }`,
  'do-while': (pause, body) => `let i = 0; do { const p = i; ${pause}; ${body} } while (i++ < 1);`,
  nested: (pause, body) => `for (const o of [1]) { for (const p of [o, 2]) { ${pause}; ${body} } }`,
  'for-await': (pause, body) => `for await (const p of [1, 2]) { ${pause}; ${body} }`,
};
const functions: Record<string, (body: (pause: string) => string) => string> = {
  async: (body) => `await (async () => { ${body('await 1')} })();`,
  generator: (body) => `for (const step of (function* () { ${body('yield 1')} })());`,
  'async generator': (body) =>
    `for await (const step of (async function* () { ${body('yield await 1')} })());`,
};
const lines = ['class Own { own = 1; }', '(async () => {'];
for (const [kind, wrap] of Object.entries(functions))
  for (const [name, loop] of Object.entries(loops)) {
    if (kind === 'generator' && name === 'for-await') continue;
    for (const made of Object.values(classes)) {
      lines.push(
        `{ const made = [], reads = []; ${wrap((pause) => loop(pause, `const K = ${made}; class D extends K {} made.push(new K(p), new D(p)); reads.push(() => [p, K.name, String(K.s ?? K.y ?? K.made)]);`))} console.log(${lines.length}, JSON.stringify([made.map((x) => [Object.keys(x).join(), x instanceof Error, x instanceof Own, x.p ?? x.k ?? x.x, Object.prototype.toString.call(x)]), reads.map((read) => read())])); }`,
      );
    }
  }
lines.push('})();');

describe('classes in loops that pause', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  const targets = ['es5', 'es2015', 'es2017', 'react-native'];
  const forms: [string, string[]][] = [
    ['plain', []],
    ['minified', ['--minify', '--keep-names']],
  ];
  test.each(
    targets.flatMap((target) => forms.map(([form, args]) => [target, form, args] as const)),
  )('%s, %s', async (target, _form, args) => {
    const fixture = await createFixture({ 'entry.js': lines.join('\n') });
    cleanup = fixture.cleanup;
    const entry = join(fixture.dir, 'entry.js');
    const out = join(fixture.dir, 'out.cjs');
    const kind = target === 'react-native' ? '--platform=react-native' : `--target=${target}`;
    const built = await runZntc(['--bundle', entry, kind, '--format=iife', '-o', out, ...args]);
    expect(built.exitCode, built.stderr).toBe(0);
    const ran = await runNode(out);
    expect(ran.stdout, ran.stderr).toBe((await runNode(entry)).stdout);
  });
});
