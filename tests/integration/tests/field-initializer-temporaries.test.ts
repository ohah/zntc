import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// `a ?? b`, `a?.b` 를 낮추면 임시 변수가 필요하다. 필드의 초기값은 생성자로 옮겨지지만 그 변수는 클래스 밖에
// 선언된다. 둘의 스코프가 어긋나 es2015~es2019 에서 이런 필드가 있는 클래스마다 빌드가 멈췄다.
const values = {
  nullish: 'this.config.mode ?? 1',
  optional: 'this.config?.size',
  call: 'this.config.none?.() ?? 2',
  assignment: '(this.config.late ??= 3)',
  'an outer name': 'outer.mode ?? 4',
  'an arrow function': '() => this.config?.mode ?? 5',
  object: '{ mode: this.config.mode ?? 6, ...this.config }',
  power: '(this.config.size **= 2)',
  'a class in it': 'new (class { inner = outer.mode ?? 7; })().inner',
};
const classes = (value: string) => ({
  'a class': `class A { config = { size: 3 }; field = ${value}; }`,
  'a derived class': `class P { config = { size: 3 }; } class A extends P { field = ${value}; }`,
  'a class with a constructor': `class P { config = { size: 3 }; }
    class A extends P { static also = outer?.mode; constructor() { super(); this.own = this.config?.size ?? 8; } field = ${value}; }`,
  'a private field': `class A { config = { size: 3 }; #field = ${value}; get field() { return this.#field; } }`,
  'a class expression': `const A = class { config = { size: 3 }; field = ${value}; };`,
  'a class expression with a private field': `const A = ((made) => made)(class { #config = { size: 3 }; get config() { return this.#config; } #field = ${value}; get field() { return this.#field; } });`,
  'a class expression with private methods': `const A = class { config = { size: 3 }; static #made = outer.mode ?? 9; #get() { return this.field; } field = ${value}; get() { return this.#get(); } };`,
});
const places = {
  'the module': (code: string) => `{ ${code} }`,
  'a function': (code: string) => `(function () { ${code} })();`,
  'an async function': (code: string) => `await (async () => { await 0; ${code} })();`,
  'a generator': (code: string) => `[...(function* () { ${code} yield 1; })()];`,
  'a loop': (code: string) => `for (const round of [1, 2]) { ${code} }`,
};

const lines = ['const outer = {};', 'const out = [];'];
lines.push(
  "const log = (name, field) => out.push([name, typeof field === 'function' ? field() : field]);",
);
for (const [valueName, value] of Object.entries(values)) {
  for (const [className, code] of Object.entries(classes(value))) {
    for (const [placeName, place] of Object.entries(places)) {
      const name = JSON.stringify([valueName, className, placeName].join(', '));
      lines.push(place(`${code} log(${name}, new A().field);`));
    }
  }
}
lines.push('console.log(JSON.stringify(out, null, 1));');

describe('helper variables of field initializers', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  test.each([
    'es5',
    'es2015',
    'es2016',
    'es2017',
    'es2018',
    'es2019',
    'es2020',
    'es2021',
    'es2022',
    'react-native',
  ])('%s', async (target) => {
    const code = `(async () => {\n${lines.join('\n')}\n})();\n`;
    const fixture = await createFixture({ 'entry.js': code });
    cleanup = fixture.cleanup;
    const entry = join(fixture.dir, 'entry.js');
    const expected = (await runNode(entry)).stdout;
    expect(JSON.parse(expected)).toHaveLength(9 * 7 * 6);
    const kind = target === 'react-native' ? '--platform=react-native' : `--target=${target}`;
    for (const args of [[], ['--minify']]) {
      const out = join(fixture.dir, 'out.cjs');
      const built = await runZntc(['--bundle', entry, kind, '--format=iife', '-o', out, ...args]);
      expect(built.exitCode, built.stderr).toBe(0);
      const run = await runNode(out);
      expect([run.stderr, run.stdout], args.join()).toEqual(['', expected]);
    }
  });
});
