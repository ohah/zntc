import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// async 메서드의 본문은 새 함수로 옮겨진다. `switch` 의 값과 메서드의 계산된 키는 그 안쪽 스코프가 아니라 바깥에서
// 읽히는데, 비공개 멤버를 읽는 자리만 안쪽으로 옮겨서 빌드가 멈췄다.
const bodies = {
  field: 'switch (this.#t) { case 0: return "zero"; default: return "other"; }',
  method: 'switch (this.#m(1)) { case 1: return "one"; } return "none";',
  accessor: 'switch (this.#g) { case 5: return "five"; } return "none";',
  static: 'switch (K.#s) { case 7: return "static"; } return "none";',
  staticMethod: 'switch (K.#sm()) { case 8: return "eight"; } return "none";',
  brand: 'switch (#t in this) { case true: return "has"; } return "none";',
  write: 'switch ((this.#t = 3)) { case 3: return "set" + this.#t; } return "none";',
  update: 'switch (this.#t++) { case 0: return "up" + this.#t; } return "none";',
  awaited: 'switch (await this.#t) { case 0: return "awaited"; } return "none";',
  caseValue: 'switch (5) { case this.#g: return "case"; } return "none";',
  nested:
    'switch (this.#t) { case 0: switch (this.#g) { case 5: return "inner"; } } return "none";',
  closure:
    'switch (this.#t) { case 0: let q = this.#g; return (() => q + this.#t)(); } return "none";',
  arrow: 'return (() => { switch (this.#t) { case 0: return "arrow"; } })();',
  label: 'a: for (;;) { switch (this.#t) { case 0: break a; } } return "label";',
  loop: 'const r = []; for (let i = 0; i < 2; i++) { switch (this.#t + i) { case 0: r.push(() => i); break; default: r.push(() => i + this.#t); } } return r.map((f) => f()).join();',
  objectKey: 'return { [this.#g]() { return "object"; } }[5]();',
  classKey: 'return new (class { [this.#g]() { return "class"; } })()[5]();',
};
const kinds = { plain: '', async: 'async ', generator: '*', asyncGenerator: 'async *' };

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('private members that are read outside of the scope of their statement', () => {
  for (const [kind, prefix] of Object.entries(kinds)) {
    test(kind, async () => {
      const used = Object.entries(bodies).filter(
        ([, body]) => !body.includes('await') || prefix.startsWith('async'),
      );
      const first = prefix.endsWith('*') ? '(await k.run().next()).value' : 'await k.run()';
      const source = used
        .map(
          ([name, body]) =>
            `await (async () => { class K { #t = 0; static #s = 7; static #sm() { return 8; } get #g() { return 5; } #m(a) { return a; } ${prefix}#n() { ${body} } run() { return this.#n(); } use() { return [K.#s, K.#sm, this.#g, this.#m, this.#t]; } } const k = new K(); console.log('${name}', ${first}); })();`,
        )
        .join('\n');
      const fixture = await createFixture({ 'main.js': `(async () => {\n${source}\n})();` });
      cleanup = fixture.cleanup;
      const main = join(fixture.dir, 'main.js');
      const expected = (await runNode(main)).stdout;
      expect(expected.split('\n').length).toBe(used.length);
      const out = join(fixture.dir, 'out.cjs');
      for (const target of [
        '--target=es5',
        '--target=es2015',
        '--target=es2016',
        '--target=es2017',
        '--target=es2021',
        '--platform=react-native',
      ]) {
        for (const args of [[], ['--minify']]) {
          const built = await runZntc(['--bundle', main, target, ...args, '-o', out]);
          expect(built.exitCode, `${target} ${built.stderr}`).toBe(0);
          expect((await runNode(out)).stdout, [target, ...args].join(' ')).toBe(expected);
        }
      }
    });
  }
});
