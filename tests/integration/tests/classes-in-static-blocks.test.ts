import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// 비공개 멤버와 static 블록을 함께 낮추면 블록의 내용은 두 번 방문된다. 블록 안의 이름 없는 클래스는 첫 방문에서
// 함수로 감싸이고, 두 번째 방문은 그 함수를 복사한다.
const inner = {
  field: 'class { #q = 1; read() { return this.#q; } }',
  method: 'class { #q() { return 2; } read() { return this.#q(); } }',
  accessor: 'class { get #q() { return 3; } read() { return this.#q; } }',
  static:
    'class { static #q = 4; read() { return this.constructor.at(); } static at() { return this.#q; } }',
  extends: 'class extends Base { #q = 5; read() { return this.#q + this.base; } }',
  nested:
    'class { #q = new (class { #r = 6; get r() { return this.#r; } })(); read() { return this.#q.r; } }',
  block:
    'class { static { this.made = new (class { #r = 7; get r() { return this.#r; } })(); } #q; read() { return this.constructor.made.r; } }',
};
const places: Record<string, (made: string) => string> = {
  value: (made) => `this.K = (0, ${made});`,
  created: (made) => `this.K = new (${made})().constructor;`,
  argument: (made) => `this.K = ((x) => x)(${made});`,
  array: (made) => `this.K = [${made}][0];`,
  arrow: (made) => `this.K = (() => ${made})();`,
  condition: (made) => `this.K = this.none ?? (${made});`,
};
const outer = {
  field: '#p = 8; own() { return this.#p; }',
  method: '#p() { return 9; } own() { return this.#p(); }',
  static: 'static #p = 10; own() { return Outer.#p; }',
};
const lines = ['class Base { base = 1; }'];
let printed = 0;
for (const own of Object.values(outer))
  for (const place of Object.values(places))
    for (const made of Object.values(inner)) {
      lines.push(
        `{ class Outer { static { ${place(made)} } ${own} } console.log(new Outer.K().read(), new Outer().own()); }`,
      );
      printed++;
    }

describe('unnamed classes with private members inside static blocks', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  test.each(['es5', 'es2015', 'es2021', 'react-native'])('%s', async (target) => {
    const fixture = await createFixture({ 'entry.js': lines.join('\n') });
    cleanup = fixture.cleanup;
    const entry = join(fixture.dir, 'entry.js');
    const expected = (await runNode(entry)).stdout;
    expect(expected.trim().split('\n').length).toBe(printed);
    const kind = target === 'react-native' ? '--platform=react-native' : `--target=${target}`;
    for (const args of [[], ['--minify']]) {
      const out = join(fixture.dir, 'out.cjs');
      const built = await runZntc(['--bundle', entry, kind, ...args, '-o', out]);
      expect(built.exitCode, built.stderr).toBe(0);
      expect((await runNode(out)).stdout, [target, ...args].join(' ')).toBe(expected);
    }
  });
});
