import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// 변환은 전역 이름을 코드에 적는다: private 필드의 `WeakMap`, define 값의 `Math`. 한 파일로 묶이면 다른 모듈의
// 최상위 변수가 같은 이름을 가질 수 있다. 그 변수가 비켜야 한다.
const globals = [
  'Array',
  'Error',
  'Map',
  'Math',
  'Number',
  'Object',
  'Promise',
  'Proxy',
  'Reflect',
  'Set',
  'String',
  'Symbol',
  'TypeError',
  'WeakMap',
  'WeakSet',
];
const code = `
  class Private { #field = 'field'; #method() { return this.#field; } static #shared = 'shared'; get accessor() { return this.#method() + (#field in this); } static read() { return Private.#shared; } }
  class Child extends Private { constructor(...values) { super(); this.values = [...values, 1]; } *each() { yield* this.values; } ['key' + 1] = 2; static made = 'made'; }
  const { a = 1, ...others } = { b: 2, c: 3 };
  const seen = [new Child(4, 5).accessor, Private.read(), [...new Child(6).each()].join(), new Child().key1, Child.made, a, { ...others, d: 4 }.d, 2 ** 3, others?.b ?? 0];
  for (const [index, value] of ['x', 'y'].entries()) seen.push(index + value);
  (async () => { for await (const value of [1, 2]) seen.push(await value); try { null.x; } catch { seen.push('caught'); } console.log(seen.join()); })();`;

describe('globals that the transform writes', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  for (const target of [
    '--target=es5',
    '--target=es2015',
    '--target=es2021',
    '--platform=react-native',
  ]) {
    for (const args of [[], ['--minify']]) {
      test(`are not hidden by variables of other modules, ${[target, ...args].join(' ')}`, async () => {
        const fixture = await createFixture({
          'names.js': `${globals.map((name) => `const ${name} = '${name}';`).join(' ')} export const names = [${globals.join(', ')}].length;`,
          'entry.js': `import { names } from './names.js'; if (names !== ${globals.length}) throw names;\n${code}`,
          'define.js':
            "import { names } from './names.js'; function read(input) { return FLAG; } console.log(names, read(40), read(1));",
        });
        cleanup = fixture.cleanup;
        const build = async (entry: string, ...more: string[]) => {
          const out = join(fixture.dir, `${entry}.out.cjs`);
          const built = await runZntc([
            '--bundle',
            join(fixture.dir, entry),
            target,
            '--format=iife',
            '-o',
            out,
            ...args,
            ...more,
          ]);
          expect(built.exitCode, built.stderr).toBe(0);
          return (await runNode(out)).stdout;
        };
        expect(await build('entry.js')).toBe((await runNode(join(fixture.dir, 'entry.js'))).stdout);
        expect(await build('define.js', '--define:FLAG=Math.max(input, 2)')).toBe(
          `${globals.length} 40 2`,
        );
      });
    }
  }
});
