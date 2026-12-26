import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// 낮춘 생성자에서 `this` 는 super() 가 돌아온 뒤에만 있다. 그 앞에서 읽을 수 있는 자리만 검사하고, 필드의 값과
// 생성자 본문의 super() 문장 뒤에서는 검사하지 않는다.
const certain = `
  class Base { constructor(value) { this.value = value; } get() { return this.value; } }
  class Fields extends Base { own = this.value; read = () => this.value; static make() { return new Fields(1); } }
  class After extends Base {
    constructor() { super(2); this.own = this.value; this.read = () => this.value; if (this.own > 5) return; this.last = [1].map((x) => x + this.own + super.get()); }
  }
  class Named extends Base { constructor(value, more = 3) { super(value + more); [this.first = 4] = []; } }
  const one = Fields.make(), two = new After(), three = new Named(1);
  console.log(JSON.stringify([one.own, one.read(), two.read(), two.last, three]), one.read.name);`;
const uncertain = `
  class Base { constructor(run) { if (run) run(); } }
  const error = (make) => { try { make(); return 'none'; } catch (e) { return e.name; } };
  class Before extends Base { constructor() { const read = () => this; read(); super(); } }
  class Argument extends Base { constructor() { super(() => this); } }
  class Sometimes extends Base { constructor(yes) { if (yes) super(); this.done = 1; } }
  class Tried extends Base { constructor() { try { super(() => { throw 1; }); } catch {} this.done = 1; } }
  class Late extends Base { constructor(yes) { const start = () => super(); if (yes) start(); return yes ? undefined : this; } }
  class Twice extends Base { constructor() { super(); super(); } }
  class Inner extends Base { constructor() { class In extends Base { [error(() => this)] = 1; constructor() { super(); this.own = this; } } super(); this.keys = Object.keys(new In()); } }
  console.log(error(() => new Before()), error(() => new Argument()), error(() => new Sometimes()), error(() => new Sometimes(1)),
    error(() => new Tried()), error(() => new Late()), error(() => new Late(1)), error(() => new Twice()), new Inner().keys.join());`;

describe('checks of this in lowered constructors', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  for (const args of [
    ['--target=es5'],
    ['--target=es5', '--minify'],
    ['--platform=react-native'],
    ['--platform=react-native', '--minify'],
  ]) {
    const build = async (code: string) => {
      const fixture = await createFixture({ 'entry.js': code });
      cleanup = fixture.cleanup;
      const entry = join(fixture.dir, 'entry.js');
      const out = join(fixture.dir, 'out.cjs');
      const built = await runZntc(['--bundle', entry, '--format=iife', '-o', out, ...args]);
      expect(built.exitCode, built.stderr).toBe(0);
      expect((await runNode(out)).stdout).toBe((await runNode(entry)).stdout);
      return await Bun.file(out).text();
    };

    test(`are left out where super() has returned, ${args.join(' ')}`, async () => {
      const code = await build(certain);
      if (!args.includes('--minify')) expect(code).not.toMatch(/__assertThisInitialized\(_this/);
    });

    test(`stay where super() may not have run, ${args.join(' ')}`, async () => {
      const code = await build(uncertain);
      if (!args.includes('--minify')) expect(code).toMatch(/__assertThisInitialized\(_this/);
    });
  }
});
