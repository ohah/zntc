import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// What stands behind "of" reads names that no file declares.
const source = `globalThis.numbers = async function* (count) { for (let i = 1; i <= count; i++) yield i; };
globalThis.wrap = (list) => list;
globalThis.stored = [Promise.resolve(8), 9];
const log = [];
async function* plain() { for await (const item of numbers(2)) yield item; }
async function* named() { for await (const item of stored) yield item; }
async function* object(from) { for await (const item of { [Symbol.asyncIterator]: from }) yield item; }
async function* closure() { for await (const item of wrap([() => numbers, 2].filter(Number))) yield item; }
async function* labeled() {
  outer: for await (const a of numbers(3)) {
    for await (const b of numbers(3)) {
      if (b === 2) continue outer;
      if (a === 3) break outer;
      yield a * 10 + b;
    }
  }
}
async function* branches(flag) {
  if (flag) for await (const item of numbers(1)) yield item;
  else for await (const item of stored) yield item;
  switch (flag) { case true: for await (const item of numbers(1)) yield -item; }
  try { for await (const item of numbers(5)) { if (item > 1) throw new Error('stop'); yield item; } } catch (error) { yield error.message; }
}
async function* reads() { let last; for await (last of numbers(3)); yield last; const f = async function* () { for await (const x of numbers(1)) yield x; }; yield* f(); }
class Source {
  #inner = 2;
  async *items() { for await (const item of numbers(this.#inner)) yield item + this.#inner; }
  static async *all() { for await (const item of wrap(new Source().items())) yield item; }
}
const arrow = { async *each(...rest) { for await (const item of wrap(rest)) yield item; } };
async function all(iterable) { const list = []; for await (const item of iterable) list.push(item); log.push(list); }
(async () => {
  await all(plain()); await all(named()); await all(object(() => numbers(2))); await all(closure()); await all(labeled());
  await all(branches(true)); await all(branches(false)); await all(reads()); await all(Source.all()); await all(arrow.each(1, 2));
  console.log(JSON.stringify(log));
})();
`;

describe('for await over something global in an async generator', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  let expected: string;
  beforeAll(async () => {
    fixture = await createFixture({ 'entry.mjs': source });
    expected = (await runNode(join(fixture.dir, 'entry.mjs'))).stdout;
  });
  afterAll(() => fixture.cleanup());

  const targets = ['es5', 'es2015', 'es2016', 'es2017', 'es2018', 'es2021'];
  for (const flags of [
    ...targets.map((target) => [`--target=${target}`]),
    ...targets.map((target) => ['--bundle', `--target=${target}`]),
    ['--bundle', '--minify', '--target=es5'],
    ['--bundle', '--minify', '--target=es2017'],
    ['--bundle', '--platform=react-native'],
  ]) {
    test(flags.join(' '), async () => {
      const out = join(fixture.dir, `${flags.join('').replace(/\W/g, '')}.mjs`);
      const built = await runZntc([join(fixture.dir, 'entry.mjs'), ...flags, '-o', out]);
      expect(built.exitCode, built.stderr).toBe(0);
      expect((await runNode(out)).stdout).toBe(expected);
    });
  }
});
