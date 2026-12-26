import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// Private methods that call themselves and name their class.
const source = `class Tree {
  constructor(depth) { this.depth = depth; this.made = 0; }
  #plain(n) { return n ? this.#plain(n - 1) + 1 : Tree.name; }
  async #later(n) { try { if (n === 0) throw new Tree(7); return await this.#later(n - 1); } catch (error) { return error instanceof Tree ? error.depth + n : error; } }
  *#each(n) { yield n; if (n) yield* this.#each(n - 1); else yield new Tree(9).depth; }
  async *#stream(n) { yield Tree.name + n; if (n) yield* this.#stream(n - 1); }
  get #count() { return this.made++ < 3 ? this.#count : Tree.name + this.made; }
  set #total(value) { if (value > 2) this.#total = value - 1; else this.made = Tree.name + value; }
  #inner(n) { const again = () => (n-- > 0 ? this.#inner(n) : Tree); return again(); }
  #first(n) { return n ? this.#second(n - 1) : Tree.name; }
  #second(n) { return n ? this.#first(n - 1) : new Tree(3).depth; }
  static #shared(n) { return n ? Tree.#shared(n - 1) : Tree.name; }
  #value(n, own = () => this.#value) { return n ? own().call(this, n - 1) : Tree.name; }
  async run() {
    const streamed = [];
    for await (const item of this.#stream(2)) streamed.push(item);
    const count = this.#count;
    this.#total = 5;
    return [this.#plain(2), await this.#later(2), [...this.#each(2)], streamed, count, this.made, this.#inner(2) === Tree, this.#first(2), this.#first(3), Tree.#shared(2), this.#value(2)];
  }
}
const Named = class Own { #a(n) { return n ? this.#a(n - 1) : Own.name; } run() { return this.#a(2); } };
new Tree(1).run().then((all) => console.log(JSON.stringify([all, new Named().run()])));
`;

describe('private methods that call themselves', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  let expected: string;
  beforeAll(async () => {
    fixture = await createFixture({ 'entry.mjs': source });
    expected = (await runNode(join(fixture.dir, 'entry.mjs'))).stdout;
  });
  afterAll(() => fixture.cleanup());

  for (const target of ['es5', 'es2015', 'es2017', 'es2021', 'esnext']) {
    for (const flags of [[], ['--bundle'], ['--bundle', '--minify', '--keep-names']]) {
      test(`${target} ${flags.join(' ')}`, async () => {
        const out = join(fixture.dir, `${target}${flags.length}.mjs`);
        const entry = join(fixture.dir, 'entry.mjs');
        const built = await runZntc([entry, `--target=${target}`, ...flags, '-o', out]);
        expect(built.exitCode, built.stderr).toBe(0);
        expect((await runNode(out)).stdout).toBe(expected);
      });
    }
  }

  test('--platform=react-native', async () => {
    const out = join(fixture.dir, 'native.js');
    const entry = join(fixture.dir, 'entry.mjs');
    const built = await runZntc(['--bundle', entry, '--platform=react-native', '-o', out]);
    expect(built.exitCode, built.stderr).toBe(0);
    expect((await runNode(out)).stdout).toBe(expected);
  });
});
