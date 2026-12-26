import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// 필드 초기화는 어느 `super()` 뒤에서도 실행된다. 호출마다 사본을 두면 필드 안의 함수와 클래스가 자기 이름과
// 스코프를 잃어 빌드가 멈췄다. 그래서 초기화는 함수 하나에 있고 각 `super()` 뒤에서 그 함수를 부른다.
const programs: Record<string, string> = {
  'functions and classes in fields': `
    class B { constructor(v) { this.v = v; } }
    class K extends B { a = this.v; b = () => this; c = class In { static me = In === K; }; #p = function named() { return typeof named; }; get p() { return this.#p(); }
      constructor(x) { x ? super(1) : super(2); } }
    for (const x of [0, 1]) { const k = new K(x); console.log(k.a, k.b() === k, k.c.me, k.p); }`,
  'a second call that throws': `
    class K extends Map { #p = function () { return Object.keys(this).length; }; x = { k: 1 }; q() { return this.#p(); }
      constructor(arg) { super(arg); try { super(arg); } catch (e) { console.log(e.name); } } }
    const k = new K(); console.log(k.q(), k.x);`,
  'calls in arrows and switches': `
    class B { constructor() { this.n = new.target === K; } }
    class K extends B { a = new.target; ['b' + 2] = [1, 2].map((q) => q * 2); o = { m() { return this.v; }, v: 4 };
      constructor(x) { const go = () => super(); switch (x) { case 1: super(); break; case 2: go(); break; default: super(); } this.z = this.b2.length; } }
    for (const x of [1, 2, 3]) { const k = new K(x); console.log(JSON.stringify(k), k.o.m(), k.a); }`,
  'super in fields': `
    class B { get() { return 'base'; } }
    class K extends B { a = super.get(); b = () => super.get(); constructor(x) { try { if (x) super(); else throw 1; } catch { super(); } } }
    for (const x of [0, 1]) { const k = new K(x); console.log(k.a, k.b()); }`,
  'loops and await in fields': `
    const _fields = 'mine'; class B {}
    class K extends B { a = (() => { const r = []; for (let i = 0; i < 3; i++) r.push(() => i); return r.map((f) => f()); })(); c = async () => { await 0; return [this.a.length, _fields]; };
      constructor(_f) { if (_f) super(); else super(); } }
    Promise.all([new K(1).c(), new K(0).c()]).then((all) => console.log(all.join()));`,
};

describe('fields of a constructor with several super() calls', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  for (const args of [
    ['--target=es5'],
    ['--platform=react-native'],
    ['--target=es2015'],
    ['--target=es2021'],
    ['--target=es5', '--minify'],
  ])
    for (const [name, code] of Object.entries(programs))
      test(`${name}, ${args.join(' ')}`, async () => {
        const fixture = await createFixture({ 'entry.js': code });
        cleanup = fixture.cleanup;
        const entry = join(fixture.dir, 'entry.js');
        const out = join(fixture.dir, 'out.cjs');
        const built = await runZntc(['--bundle', entry, '--format=iife', '-o', out, ...args]);
        expect(built.exitCode, built.stderr).toBe(0);
        const ran = await runNode(out);
        expect(ran.stdout, ran.stderr).toBe((await runNode(entry)).stdout);
      });
});
