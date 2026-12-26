import { afterEach, describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

const targets = {
  'react-native': ['--platform=react-native', '--target=es5', '--format=iife'],
  hermes: ['--platform=react-native', '--format=iife'],
  browser: ['--platform=browser', '--target=es5', '--format=iife'],
  'browser minified': ['--platform=browser', '--target=es5', '--format=iife', '--minify'],
};

/** Each source reports through `R(...)` and may use top-level `await`. */
const cases: Record<string, string> = {
  'constructor default reads a global': `
    class A { constructor(a = Math, b = [a === Math], c = () => JSON) { this.v = [a === Math, b, c() === JSON, A.length, arguments.length]; } }
    R(new A().v, new A(1, 2).v, new A(undefined, 3).v);`,
  'derived constructor defaults, patterns and rest': `
    class B { constructor(x) { this.x = x; } }
    class A extends B { constructor(a = Infinity, { b = NaN, ...r } = { b: 2, z: Date.name }, ...rest) { super(a); this.v = [String(a), b, r, rest, new.target === A]; } }
    R(new A().v, new A().x === Infinity, new A(1, { q: 1 }, 4, 5).v);`,
  'constructor defaults run after the fields of a base class': `
    const log = []; const mark = (x) => (log.push(x), x);
    class A { p = mark('field'); constructor(a = mark('default'), { b = this.p } = {}, ...r) { mark('body'); this.v = [a, b, r, arguments.length, A.length]; } }
    class C { q = { k: 1 }; constructor(a = this.q?.k ?? 9, b = [...'ab'], { c = this.q.k + 1, ...d } = { z: 1 }) { this.v = [a, b, c, d]; } }
    R(log, new A().v, log, new C().v, new C(3, 4, { c: 5, e: 6 }).v);`,
  'logical assignment to a computed member before its const is ready': `
    const log = [];
    const f = (k, v) => { log.push(m[k] ??= v, m[k] ||= 9, m[k] &&= v + 1, m.n **= 2, m[k] += 1); return Object.keys(m); };
    const m = { n: 3 }; const keys = f('a', 4);
    const seen = []; const o = { get p() { seen.push('get'); return null; }, set p(v) { seen.push('set' + v); } };
    (() => { o.p ??= 5; o['p'] ||= 6; })();
    class S { static q = {}; static t(k) { return S.q[k] ??= k + '!'; } }
    R(log, keys, m, seen, S.t('z'), S.q);`,
  'function declarations inside async and generator methods': `
    class B { b() { return 'b'; } }
    class A extends B {
      async p(x) { function d(y) { return y + x; } await 0; return [d(1), super.b(), typeof d]; }
      *g(n) { function* i() { yield n; } yield* i(); function n2() { return A.name; } yield n2(); }
      static async s() { return h(); function h() { return 'hoisted'; } }
      async #q() { function z() { return 7; } return z(); }
      q() { return this.#q(); }
    }
    const a = new A(); R(await a.p(2), [...a.g(5)], await A.s(), await a.q());`,
  'async arrow parameters with defaults': `
    const f = async (options = [], rationale, ...r) => { await 0; return [options, rationale, r]; };
    const g = async (a, { b = 1, c } = {}, d = c) => { await 0; return [a, b, c, d]; };
    const h = async (x, y = x + 1) => { await 0; return () => x + y; };
    R(await f(), await f(1, 2, 3), await g(1), await g(1, { b: 2, c: 3 }, 4), (await h(3))(), f.length, g.length, h.length);`,
  'async arrow defaults read the outer this and arguments': `
    const o = { v: 3, m() { return (async (a = this.v, b, c = arguments[0]) => { await 0; return [a, b, c, this.v]; })(undefined, 2); } };
    R(await o.m(9));`,
  'optional calls that follow optional calls': `
    const log = [];
    const leaf = { k: 4, v(x) { log.push('v'); return [this.k, x]; }, off: null };
    const root = { n: 1, get() { log.push('get' + this.n); return leaf; }, none() { return null; } };
    const run = (i, x) => [i?.get?.()?.v?.(x), i?.get?.()?.off?.(log.push('no')), i?.none?.()?.v?.(log.push('no')), i?.get?.().v?.(x), i?.['get']?.()?.['v']?.(x), i?.lost?.()?.v?.(x)];
    R(run(root, 7), run(null, 8), run(undefined, 9), log);`,
  'a skipped optional part skips the whole chain': `
    const log = []; const key = 'f';
    const mk = (d) => ({ n: d, f(...a) { log.push('f' + d + a); return d > 2 ? null : mk(d + 1); }, get o() { log.push('o' + d); return d > 2 ? undefined : mk(d + 1); } });
    const r = mk(0);
    const sync = [
      () => r?.miss?.().g?.().f(), () => r.miss?.()?.o.f?.(), () => r.o?.o.o?.[key]?.().f?.(), () => r?.f?.(1).f?.(2).o.o.f?.(3)?.n,
      () => r.f?.(...[1, 2]).n, () => r?.f?.(...[1])?.f(...[2]).n, () => delete r?.miss?.().g?.().f, (a = r?.miss?.()?.g?.(4)) => a,
    ];
    const show = (f) => { try { const v = f(); return v === undefined ? 'undefined' : v && typeof v === 'object' ? '#' + v.n : v; } catch (e) { return e.name; } };
    async function inner(x) {
      const nested = (q, a = q?.f?.()?.f?.()) => a;
      return [r?.f?.(await x).n, r.miss?.o?.o.f?.(await x), r?.o?.f?.(...[await x])?.f?.(await 2).n, nested(r).n, nested(null)];
    }
    function* gen() { yield (() => r?.f?.()?.f?.())().n; }
    R(sync.map(show), (await inner(5)).map((v) => (v === undefined ? 'undefined' : v)), [...gen()], log);`,
  'private names in the head of a switch': `
    class C {
      #k = 2; static #s = 3; get #g() { return 4; } #m() { return 5; }
      run() {
        const seen = [];
        switch (this.#k) { case 2: seen.push(() => 'field'); }
        switch (C.#s) { case this.#k: break; default: seen.push(() => 'static'); }
        switch (this.#g) { }
        switch (this.#m()) { case 5: { let q = this.#k; seen.push(() => q + this.#m()); } }
        return seen.map((read) => read());
      }
      async later() { switch (await this.#m()) { case 5: return this.#g; } }
      *each() { switch (this.#g) { case 4: yield this.#k; } }
    }
    R(new C().run(), await new C().later(), [...new C().each()]);`,
  'arguments in a block of a function with parameter defaults': `
    const f = function (a = 1, b) { if (b) { return arguments.length; } for (const i of [0]) { return [a, i, arguments.length, arguments[0] === undefined]; } };
    function g(a = 1) { try { switch (a) { case 1: { let n = arguments.length; return () => n + arguments.length; } } } finally { a = 0; } }
    class M {
      constructor(a = 4) { { this.v = [a, arguments.length]; } }
      m(a = 2) { { { return [a, arguments.length]; } } }
      static s({ a } = { a: 3 }) { while (a) { return [a, arguments.length]; } }
    }
    const o = { m(a = 5, ...r) { if (r) { return [a, r, arguments.length]; } } };
    R(f(), f(1, 2), f(undefined), g()(), new M().m(), new M(1).m(undefined, 0), M.s(), new M().v, o.m(undefined, 6), f.length, g.length);`,
  'a switch is the whole body of a loop over values': `
    const seen = [];
    const run = (list) => {
      for (const r of list) switch (r) { case 1: { let i = r * 10; seen.push(() => i); break; } default: seen.push(() => r); }
      for (const [k] of [[3], [4]]) switch (typeof (() => k)()) { case 'number': seen.push(() => k); }
      for (const o of [{ p: 5 }]) switch (0) { case o.p - 5: let { p } = o; seen.push(() => p + o.p); }
    };
    run([1, 2]);
    await (async () => { for (const r of [7, 8]) switch (await r) { default: seen.push(() => r); } })();
    R(seen.map((read) => read()));`,
  'private names that look like generated variables': `
    const none = null; none?.x?.y;
    class P {
      #loop = 1; #step = 2; #ret = 3; #h = 4; #a = 5; #state = 6; #b() { return 7; }
      run(list) {
        const seen = [];
        for (const n of list) { const i = n; if (i === 9) return 'nine'; seen.push(() => i + this.#loop + this.#step + this.#ret); }
        return seen.map((read) => read());
      }
      *all({ k = 1 } = {}) { for (; k < 3 || (k < 5 && (yield k + this.#state)); ) k++; }
      *rest({ k } = { k: 2 }) { for (; k && this.#h; k--) yield this.#h + this.#a + this.#b(); }
    }
    R(new P().run([1, 2]), new P().run([9]), [...new P().all()], [...new P().rest()]);`,
  'loops in functions inside of async and generator functions': `
    async function run() {
      const seen = []; const add = () => { for (let i = 0; i < 3; i++) seen.push(() => i); };
      class A { m() { for (let i = 3; i < 5; i++) { if (i === 4) return 'four'; seen.push(() => i); } } }
      await 0; add();
      return [new A().m(), seen.map((read) => read())];
    }
    function* each() { const seen = []; const o = { m() { for (let i = 5, end = 7; i < end; i++) seen.push(() => i + end); } }; o.m(); yield seen.map((read) => read()); }
    R(await run(), [...each()]);`,
  'labels of loops with functions in their body': `
    const seen = [];
    const run = (list) => {
      a: for (const r of list) switch (r) { case 1: seen.push(() => 'skip' + r); continue a; default: seen.push(() => 'last' + r); }
      b: for (let r of list) { for (const s of list) { seen.push(() => r + ':' + s); if (s === 2) continue b; if (r === 3) break b; } }
      c: for (const r in { x: 1, y: 2 }) { seen.push(() => r); for (;;) { continue c; } }
      d: for (let i = 0; i < 3; i++) { seen.push(() => i); do { if (i) break d; } while (false); }
    };
    run([1, 2, 3]);
    await (async () => { e: for await (const r of [7, 8, 9]) { seen.push(() => r); for (;;) { if (r === 8) break e; continue e; } } })();
    R(seen.map((read) => read()));`,
  'declarations in a switch without await in an async or generator loop': `
    const kept = [];
    async function later(list) {
      for (const x of list) {
        kept.push(() => x);
        switch (x) {
          case 1: const { b } = { b: 2 }; kept.push(() => b + x); break;
          default: let c = 3, [d] = [4]; c++; class E { v = x * 10; } kept.push(() => c + d + new E().v);
        }
      }
      await 0;
    }
    function* each(list) {
      for (const x of list) {
        kept.push(() => x);
        switch (x) { case 1: const [b] = [x + 5]; kept.push(() => b); }
      }
      yield list.length;
    }
    await later([1, 2]);
    R([...each([1, 3])], kept.map((read) => read()));
  `,
  'var in loops inside of loops with functions in their body': `
    const pairs = [{ u: 3 }, { u: 4 }];
    function names() {
      const kept = [];
      for (const x of [1, 2]) {
        kept.push(() => x);
        for (const y of [3, 4]) { var u = y + x, last; kept.push(() => y); last = u; }
      }
      return [u, last, kept.map((read) => read())];
    }
    function patterns() {
      const kept = [];
      for (const y of pairs) { var { u, w = 7 } = y, [z] = [9]; kept.push(() => y); }
      for (const x of [1, 2]) {
        kept.push(() => x);
        for (const y of pairs) { var { u: deep } = y; kept.push(() => y); }
      }
      return [u, w, z, deep, kept.length];
    }
    function control() {
      const kept = [];
      outer: for (let i = 0; i < 3; i++) {
        kept.push(() => i);
        switch (i) {
          case 0: for (const y of [3, 4]) { var first = y; kept.push(() => y); }
          case 1: break;
          default: for (const y of [5, 6]) { var u = y; kept.push(() => y); if (y > 5) break outer; }
        }
      }
      return [first, u, kept.map((read) => read())];
    }
    const later = (() => b); for (const x of [1, 2]) { let c = later; for (const y of [1, 2]) { var u = y; kept(() => c); } }
    let b = 1; function kept(f) { f(); }
    R(names(), patterns(), control(), u);
  `,
  'a constructor without super() in a class with fields': `
    class Base { constructor() { this.base = 1; } }
    const seen = [];
    const run = (make) => { try { return make(); } catch (error) { return error.name; } };
    class Never extends Base { field = seen.push('never'); constructor(value) { if (value) return { value }; } }
    class Private extends Base { #a = 1; read = () => this.#a; static n = 2; constructor() { return Object.create(Private.prototype); } m() { return 'm'; } }
    class Own extends Object { s = 1; constructor() { return { z: 1 }; } }
    class Later extends Base { s = 5; constructor() { const call = () => super(); call(); } }
    class Uses extends Base { s = 1; constructor() { try { this.q = 1; } catch (error) { return { z: error.name }; } } }
    const object = new Private();
    R(run(() => new Never(3).value), run(() => new Never().value), object.m(), object.read, Private.n, new Own(), new Later().s, new Uses(), seen);
  `,
  'private names in the keys of a class inside of a class': `
    class Outer {
      #key = 1;
      static #name = 'z';
      field() { return class { static [this.#key] = 2; }[1]; }
      method() { class Inner { static [this.#key]() { return this.name; } } return Inner[1](); }
      getter() { return class { static get [this.#key]() { return 4; } }[1]; }
      instance() { return new (class { [this.#key] = 5; [this.#key + 1]() { return 6; } })(); }
      static make() { return class extends (Outer.#name, Object) { [Outer.#name]() { return 7; } }; }
    }
    const outer = new Outer(), made = outer.instance();
    R(outer.field(), outer.method(), outer.getter(), made[1], made[2](), new (Outer.make())().z());
  `,
  'a loop without a head next to a class in generators and async functions': `
    const kept = [];
    function* each() {
      {
        let i = 0;
        while (i < 2) { const seen = i++; kept.push(() => seen); }
        class Local { static self = Local; me() { return Local === Local.self; } }
        yield new Local().me();
      }
    }
    async function later() {
      {
        do { let last = 'last'; kept.push(() => last); } while (false);
        class Local { static n = 3; twice() { return Local.n * 2; } }
        await 0;
        return new Local().twice();
      }
    }
    R([...each()], await later(), kept.map((read) => read()));
  `,
  'loops with the same variable inside of a loop with functions': `
    class Other { field = 1; }
    const kept = [], seen = [], classes = [];
    let n = 0;
    while (n++ < 2) {
      let turn = n; kept.push(() => turn);
      for (let i = 0; i < 2; i++) { let copy = i; kept.push(() => copy + turn); }
      for (let i = 5; i < 7; i++) { seen.push(i); }
      for (const key in { a: 1 }) { let copy = key; classes.push(class { value = copy; }); }
      for (const key of ['b']) { seen.push(key); }
      { let key = 'c'; seen.push(key); }
    }
    R(kept.map((read) => read()), seen, classes.map((Kept) => new Kept().value));
  `,
  'class expressions with fields in blocks of async and generator functions': `
    const made = [];
    async function later() {
      { const it = 1; made.push(class { z = it; }); await 0; }
      { const it = 2; made.push(class extends Object { z = it; }); }
      { const it = 3; made.push(function self(n = it) { return new.target ? { z: self() } : n; }); }
    }
    function* each() {
      try { const it = 4; made.push(class { z = it; }); yield it; }
      finally { const it = 5; made.push(class { z = it; }); }
    }
    await later();
    R([...each()], made.map((Made) => new Made().z));
  `,
  'field initializers and variables of the constructor with the same name': `
    const x = 'outer', made = [];
    class Block { z = x; #p = x; constructor() { { let x = 'inner'; this.y = x; } } get p() { return this.#p; } }
    class Loop extends Block { a = x; later = () => x; constructor() { super(); for (const x of ['inner']) this.b = x; } }
    class Case { z = x; constructor() { switch (1) { case 1: class x {} this.y = typeof x; } } }
    class Body { z = x; constructor() { let x = 'inner'; this.y = x; } }
    class Parameter { z = () => x; constructor(x) { this.y = x; } }
    { const it = 1; made.push(class { z = it; }); }
    { const it = 2; made.push(class { z = it; }); }
    const loop = new Loop(), parameter = new Parameter('inner');
    R(loop.z, loop.p, loop.y, loop.a, loop.later(), loop.b, new Case(), new Body(), parameter.z(), parameter.y, made.map((Made) => new Made().z));
  `,
  'loops with the same variable next to a loop and inside of another one': `
    class Other { field = 1; }
    const kept = [];
    for (let j = 0; j < 2; j++) { const copy = j; kept.push(() => copy); }
    for (let i = 0; i < 2; i++) {
      kept.push(() => i);
      for (let j = 5; j < 7; j++) { const copy = j; kept.push(() => copy + i); }
      for (let j = 7; j < 9; j++) { const copy = j; kept.push(() => copy * i); }
    }
    for (const it of ['a']) { const copy = it; kept.push(() => copy); }
    for (const key of ['b', 'c']) { kept.push(() => key); for (const it of ['d']) { const copy = it; kept.push(() => copy + key); } }
    R(kept.map((read) => read()), new Other());
  `,
  'patterns that are assigned in a generator or async function': `
    const seen = [];
    function* each(b) {
      while (b > 2) { let a; [a, b] = [b, b - 1]; yield a; }
      for (const i of [1, 2]) { let a, rest, box = {}; [a = 5, ...rest] = [undefined, i, b]; [box.p, [box.q]] = [i, [a]]; yield [a, rest, box]; }
      if (b) { let a; const read = () => a; [a] = [b]; yield read(); } else { let c; [c] = [b]; yield c; }
      try { let a; [a] = [7]; yield a; throw [a, 4]; } catch (error) { let x; [x, error] = error; yield [x, error]; } finally { let z; [z] = [8]; yield z; }
      switch (b) { case 2: let a; [a] = [b]; yield a; default: let c; [c, a] = [a, 5]; yield [a, c]; }
      for (;;) { let a; for ([a, b] of [[b, b - 1]]) yield a; if (!b) break; }
      { let a; b = 3, [a, b] = [b, 9]; yield a; b > 1 ? ([a, b] = [b, 0]) : ([a] = [1]); yield [a, b]; }
      while (true) { let a; try { throw ([a, b] = [1, 2]); } catch (error) { yield [a, error]; } return ([a, b] = [b, a]); }
    }
    async function later(b) {
      while (b) { let a; [a, b] = [await b, b - 1]; seen.push(() => a); [a] = [a * 2]; }
      for await ([b] of [[1], [2]]) { let a; [a] = [b]; seen.push(() => a); }
    }
    await later(3);
    R([...each(4)], seen.map((read) => read()));
  `,
  'computed keys between private names with short names': `
    const list = [];
    const First = class { [list.push('k')]() { return 1; } #b() { return 2; } get() { return [this[1](), this.#b()]; } };
    const Second = class { #a = 3; [list.push('l')]() { return 4; } async #c() { return 5; } [list.push('m')] = 6; #d = 7; async get() { return [this.#a, this[2](), await this.#c(), this[3], this.#d]; } };
    class Third { static [list.push('n')] = 8; static #b = 9; static #c() { return 10; } static get() { return [this[4], this.#b, this.#c()]; } }
    R(new First().get(), await new Second().get(), Third.get());
  `,
  'short keys of assigned patterns in blocks with a pause': `
    const seen = [];
    async function later(o) {
      if (o) { let x, y; ({ x, y = 2 } = o); await 0; seen.push(x, y); }
      if (o) { let x, y; ({ x: y, ...x } = o); await 0; seen.push(x, y); }
      for (const key in o) { let x; for ({ x } of [{ x: key }]); await 0; seen.push(x); }
      { let x; const read = () => { ({ x } = o); return { x }; }; await 0; seen.push(read(), x); }
      { let x; [{ x }] = [o]; await 0; seen.push(x); }
    }
    function* each(b) { for (const i of [1, 2]) { let a, c; const read = () => a; ({ a, ...c } = { a: i, x: b }); yield [read(), c]; } }
    await later({ x: 1, z: 3 });
    R(seen, [...each(3)]);
  `,
  'a private generator that reads the name of its class': `
    class A { #own = 3; *#each(from = A) { yield from.name; for (const x of [1, 2]) yield () => [A.name, x, this.#own]; } static all() { return [...new A().#each()].map((v) => typeof v === 'function' ? v() : v); } }
    class B { static #count = 4; static *#each() { yield B.#count; yield B; } static all() { return [...B.#each()].map((v) => v === B || v); } }
    const C = class Inner { *#each() { yield Inner; yield typeof Inner; } all() { return [...this.#each()].map((v) => v === C || v); } };
    R(A.all(), B.all(), new C().all());
  `,
  'a body that changes the variable of its loop': `
    const lists = [];
    const run = (loop) => { const kept = []; loop((read) => kept.push(read)); lists.push(kept.map((read) => read())); };
    run((keep) => { for (let i = 0; i < 3;) { keep(() => i); i++; } });
    run((keep) => { for (let i = 0; i < 9; i++) { if (i % 2) { i += 2; continue; } keep(() => i); } });
    run((keep) => { for (let i = 0, j = 5; i < j; i++, j--) { j--; keep(() => [i, j]); } });
    run((keep) => { for (let i = 0; i < 3; i++) { keep(() => i++); keep(() => i); } });
    run((keep) => { for (let i = 0; i < 5; i++) { const next = () => ++i; if (i === 1) next(); keep(() => i); } });
    run((keep) => { for (let i = 0; i < 5; i++) { const copy = i; keep(() => copy); i++; } });
    run((keep) => { for (let { i, n } = { i: 0, n: 4 }; i < n; i++) { keep(() => i + n); [i] = [i + 1]; } });
    run((keep) => { outer: for (let i = 0; i < 9; i++) { for (let j = 0; j < 4; j++) { keep(() => i * 10 + j); j++; if (i > 5) break outer; if (j === 3) { i += 3; continue outer; } } } });
    run((keep) => { for (let i = 0; i < 6; i++) { try { if (i === 1) { i = 2; continue; } keep(() => i); } finally { i++; } } });
    run((keep) => { for (let i = 0; i < 9; i++) { switch (i) { case 2: i = 5; continue; case 6: i = 7; break; default: keep(() => i); } } });
    run((keep) => { for (let i = 0, head = () => i; i < 4; i++) { keep(() => i); i++; if (i > 9) keep(head); } });
    run((keep) => { for (let x of [1, 2, 3]) { keep(() => x); x *= 2; if (x === 4) continue; x++; } });
    run((keep) => { let i = 0; do { let copy = i; keep(() => copy); copy++; i += 2; } while (i < 5); });
    var _i = 'own';
    for (let i = 0; i < 3; i++) { lists.push([_i, (() => i)()]); i++; }
    const find = (list) => { for (let i = 0; i < list.length; i++) if (list.some((item) => item === list[i] && item === '-n')) return list[++i]; };
    R(lists, find(['a', '-n', '7']), _i);
  `,
  'a body with a pause that changes the variable of its loop': `
    const kept = [];
    function* each() {
      outer: for (let i = 0; i < 9; i++) {
        for (let j = 0; j < 3; j++) { yield () => i + '/' + j; j++; if (i === 2) { i = 5; continue outer; } }
        try { if (i > 7) break; } finally { i++; }
      }
    }
    async function wait() {
      for (let i = 0; i < 6; i++) { kept.push(() => i); await 0; if (i === 1) { i = 3; continue; } i += await 1; }
    }
    async function* both() { for (let i = 0; i < 6; i++) { yield () => i; i += await 1; } }
    await wait();
    for await (const read of both()) kept.push(read);
    R([...each()].map((read) => read()), kept.map((read) => read()));
  `,
  'a jump out of a loop to the label of a block': `
    const seen = [];
    const first = (list) => { found: { for (const item of list) { seen.push(() => item); if (item > 1) break found; } seen.push(() => 'none'); } };
    first([1, 2, 3]);
    first([0]);
    outer: for (const a of [1, 2, 3]) { inner: { for (const b of [1, 2]) { seen.push(() => a + '.' + b); if (a === 2) continue outer; if (b === 1) break inner; } } seen.push(() => a); }
    R(seen.map((read) => read()));
  `,
  'early reads in a loop body with a pause and a jump or a var': `
    const seen = [], kept = [];
    const read = (f) => { try { seen.push(f()); } catch (e) { seen.push(e.name); } };
    function* jumps() {
      for (const a of [1, 2]) {
        kept.push(() => a); yield a; read(() => late);
        if (a > 5) break;
        const late = a; kept.push(() => late);
      }
    }
    async function vars() {
      let n = 0;
      while (n++ < 2) {
        await n; var z = n; read(() => late);
        inner: { read(() => deep); if (n > 1) break inner; const deep = n; kept.push(() => deep); }
        switch (n) { default: read(() => chosen); let chosen = n; kept.push(() => chosen); }
        const late = z; kept.push(() => late);
      }
    }
    [...jumps()];
    await vars();
    R(seen, kept.length);
  `,
  'a class with static fields and methods in a labeled loop of a generator': `
    const kept = [];
    function* each() {
      outer: for (let i = 0; i < 3; i++) {
        class Local { static value = i; read() { return Local.value; } }
        kept.push(() => new Local().read());
        switch (i) { case 1: continue outer; }
        yield Local.value;
      }
    }
    async function later() {
      outer: for (let i = 0; i < 2; i++) {
        class Local { static value = i; read() { return Local.value; } }
        kept.push(() => new Local().read());
        switch (i) { case 0: break; }
      }
    }
    await later();
    R([...each()], kept.map((read) => read()));
  `,
  'super and this in the parameter defaults of a constructor': `
    const seen = [];
    class Base { constructor(x) { this.x = x; } get() { return this.x; } }
    class First extends Base { constructor(a = (() => super(3))()) { seen.push(a === this, this.x); } }
    class Second extends Base { constructor(self = () => this, get = () => super.get()) { super(4); seen.push(self() === this, get()); } }
    class Third extends Base { field = this.x; constructor({ a } = { a: super(5) }, ...rest) { seen.push(a === this, this.field, rest); } }
    class Fourth extends Base { #own = 6; constructor(read = () => this.#own, early = () => this) { try { early(); } catch (error) { seen.push(error.name); } super(7); seen.push(read()); } }
    new First(); new Second(); new Third(undefined, 1, 2); new Fourth();
    R(seen, First.length);
  `,
  'this, super and arguments in arrows in parameter defaults': `
    const seen = [], five = () => 5;
    function count(a = () => arguments.length, b = () => () => arguments[1]) { return [a(), b()()]; }
    class Base { get() { return this.x; } static get() { return this.x; } }
    class Sub extends Base {
      x = 1; static x = 2;
      own(a = () => super.get(), ...rest) { return a() + rest.length; }
      static own({ a } = { a: () => super.get() }) { return a(); }
      *each(a = () => super.get()) { yield a(); }
      async later(a = () => super.get()) { await 0; return a(); }
    }
    class Fields { x = 3; constructor(a = five(), b = () => a) { var a; seen.push(a, this.x); a = 4; seen.push(b()); } }
    var outer = 6;
    class Hidden extends Base { constructor(a = () => this, b = () => outer) { super(); let outer = 7; seen.push(b(), outer, a() === this); } }
    class Same extends Base { constructor(a = () => this, b = () => a) { super(); function a() { return 8; } seen.push(a(), b()() === this); } }
    const plain = { __proto__: { get() { return this.x; } }, x: 9, own(a = () => super.get()) { return a(); } };
    new Fields(); new Hidden(); new Same();
    R(seen, count(undefined, undefined, 1), new Sub().own(undefined, 1, 2), Sub.own(), [...new Sub().each()], await new Sub().later(), plain.own());
  `,
  'the prototype of a class with a base lists nothing': `
    class Base { get() { return 1; } } class Sub extends Base { own() { return 2; } } class Bare extends null { static make() { return Object.create(Bare.prototype); } }
    const listed = (object) => { const names = []; for (const name in object) names.push(name); return names; };
    const shape = (made) => { const own = Object.getOwnPropertyDescriptor(made.prototype, 'constructor'); return [own.enumerable, own.writable, own.configurable, own.value === made]; };
    const other = new Sub(); other.constructor = 5;
    R(listed(new Sub()), Object.keys(Sub.prototype), shape(Sub), shape(Bare), listed(Bare.make()), other.constructor, new Sub().constructor === Sub,
      Object.getPrototypeOf(Bare) === Function.prototype, Object.getPrototypeOf(Bare.prototype), 'toString' in Bare.make());
  `,
  'a class in a paused loop body that only a function reads': `
    const kept = [], seen = [];
    async function each(list) {
      for (const item of list) {
        await item;
        function read() { return Kept.name + new Kept().get(); }
        class Kept { get() { return item; } }
        kept.push(read);
      }
      for (let round = 0; round < 2; round++) { await 0; const make = () => new Other(); class Other { round = round; } kept.push(() => make().round); }
    }
    function* steps() { for (;;) { yield 1; function read() { return Last; } class Last {} kept.push(() => typeof read()); return; } }
    await each([1, 2]); seen.push([...steps()].length);
    R(seen, kept.map((read) => read()));
  `,
  'functions inside async functions keep their parameter defaults': `
    const outer = async (r) => {
      function plain(x) { const pick = (a = 1) => a; const same = (b) => b; return [pick(), pick(x), same(x)]; }
      async function later(x) { const read = (q, a = q?.k) => a; const own = function (a = x) { return a; }; await x; return [read(r), read(null) === undefined, own(), own(3)]; }
      function* each(x) { const twice = (a = x) => a * 2; yield twice(); yield twice(5); }
      return [plain(2), await later(7), [...each(4)]];
    };
    R(await outer({ k: 'k' }));`,
  'sibling blocks of a captured loop body reuse a name': `
    const out = [];
    for (const a of [1, 2]) {
      const fs = [];
      for (const i of [10, 20]) fs.push(() => a + i);
      for (const i of [30]) fs.push(() => a * i);
      if (a > 1) { const e = 'x' + a; fs.push(() => e); }
      if (a) { const e = 'y' + a; fs.push(() => e); }
      { let u; fs.push(() => u); u = a; }
      out.push(() => fs.map((f) => f()));
    }
    R(out.map((f) => f()));`,
  'a block-scoped let without a value starts undefined on every pass': `
    const out = [];
    for (const a of [1, 2]) {
      out.push(() => a);
      if (a) { let e; out.push(e === undefined); e = 5; }
      if (a) { let e; out.push(e === undefined); e = 6; }
      for (let k = 0; k < 2; k++) { let u; out.push(u === undefined); u = k; }
    }
    R(out.map((x) => (typeof x === 'function' ? x() : x)));`,
  'do-while in an async function keeps the variables around it': `
    async function s(max) {
      const log = [];
      { let r = 0; let n; do { await 0; n = { go: r < 5 }; if (n.go) { const t = () => 'tok' + r; log.push(t()); } r++; } while (n.go && r < max); log.push(r); }
      return log;
    }
    async function each() { const fs = []; { let r = 0; do { const t = r; await 0; fs.push(() => [t, r]); r++; } while (r < 3); } return fs.map((f) => f()); }
    function* g() { { let i = 0; do { const c = i; yield () => c; i += 2; } while (i < 6); yield () => i; } }
    R(await s(3), await s(100), await each(), [...g()].map((f) => f()));`,
  'loops of every kind share a variable across await': `
    async function s() {
      const o = [];
      { let sum = 0;
        for (let i = 0; i < 3; i++) { const c = i; await 0; o.push(() => c + i); sum += i; }
        for (const x of [4, 5]) { await 0; o.push(() => x + sum); sum += x; }
        for (const k in { a: 1, b: 2 }) { await 0; o.push(() => k + sum); }
        o.push(sum); }
      return o.map((f) => (typeof f === 'function' ? f() : f));
    }
    R(await s());`,
};

/** Programs of several modules, or scripts whose shape matters. They set `globalThis.OUT`. */
const programs: Record<string, Record<string, string>> = {
  'a var in a block shares its name with a function': {
    'entry.js': `
      function p(a) { if (a) { var fn = [1]; } function fn() { return 'f'; } return typeof fn; }
      function q(a) { for (var g of a); function g() {} return typeof g; }
      function r() { { var h; } function h() { return 2; } return h(); }
      function s(x) { { var x; } return x; }
      globalThis.OUT = JSON.stringify([p(0), p(1), q([1]), q([]), r(), s(5)]);`,
  },
  'a removed branch holds a nested function that uses arguments': {
    'entry.js': `
      function r() {
        if (process.env.NODE_ENV !== 'production') {
          (function () { function e(a) { for (var n = arguments.length, b = Array(n > 1 ? n - 1 : 0), i = 1; i < n; i++) b[i - 1] = arguments[i]; globalThis.seen = [a, b]; } e(1, 2, 3); })();
        }
        return 7;
      }
      globalThis.OUT = JSON.stringify([r()]);`,
  },
  'a namespace re-exported through two modules is used as a value': {
    'entry.js': `
      import { Value, N } from './value.js';
      const use = () => [Value.Check(1), Object.keys(Value).sort(), N.k];
      const g = (v) => v.Check(2);
      globalThis.OUT = JSON.stringify([use(), g(Value), (() => { const { Check } = Value; return Check(3); })(), { Value }.Value === Value]);`,
    'value.js': "export { Value } from './inner.js';\nexport * as N from './n.js';",
    'inner.js': "export * as Value from './v.js';",
    'v.js':
      "import { reg } from './reg.js';\nexport function Check(x) { return reg(x); }\nexport const Z = 1;",
    'reg.js':
      "const m = new Map([[1, 'one'], [2, 'two'], [3, 'three']]);\nexport const reg = (x) => m.get(x);",
    'n.js': "export const k = 'k';",
  },
  'export * from CommonJS waits until the module is loaded': {
    'entry.js': `
      import { load } from './load.cjs';
      globalThis.LOG = ['entry'];
      globalThis.DONE = import('./star.js').then(async (star) => {
        const again = load();
        globalThis.OUT = JSON.stringify([globalThis.LOG, star.pick([1, 2]), star.first, again.first, star.own]);
      });`,
    'load.cjs': "exports.load = () => require('./star.js');",
    'star.js': "export * from './names.cjs';\nexport const own = 'own';",
    'names.cjs': `
      globalThis.LOG.push('names');
      const later = (list) => { const seen = []; for (const x of list) seen.push(() => x + base); return seen.map((read) => read()); };
      const base = 10;
      exports.pick = later; exports.first = later([5])[0];`,
  },
  'an anonymous default export next to a CommonJS module': {
    'entry.js': `
      import make from './make.js';
      globalThis.OUT = JSON.stringify([make({ q: 1, z: 2 })]);`,
    'make.js':
      "import lib from './pick.cjs';\nconst { pick } = lib;\nexport default function (value) { return pick(value, 'q'); }",
    'pick.cjs':
      'module.exports = { pick: (o, ...k) => k.flat().reduce((r, x) => { r[x] = o[x]; return r; }, {}) };',
  },
};

describe('ES5 output behaves like its source', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  async function outputs(files: Record<string, string>): Promise<Record<string, string>> {
    const fixture = await createFixture({ ...files, 'package.json': '{"type":"module"}' });
    cleanup = fixture.cleanup;
    const names = Object.keys(targets) as (keyof typeof targets)[];
    await Promise.all(
      names.map(async (name, index) => {
        const result = await runZntcInDir(fixture.dir, [
          '--bundle',
          'entry.js',
          ...targets[name],
          '-o',
          `out${index}.cjs`,
        ]);
        expect(result.stderr).not.toContain('error');
        expect(result.exitCode).toBe(0);
      }),
    );
    writeFileSync(
      join(fixture.dir, 'run.mjs'),
      `import { readFileSync } from 'node:fs'; import vm from 'node:vm';
      const all = {};
      await import('./entry.js'); await globalThis.DONE; all.source = globalThis.OUT;
      for (const [index, name] of ${JSON.stringify(names)}.entries()) {
        const context = vm.createContext({ console, setTimeout, process: { env: {} } }); context.globalThis = context; context.global = context;
        try { vm.runInContext(readFileSync('out' + index + '.cjs', 'utf8'), context); await context.DONE; all[name] = context.OUT; } catch (error) { all[name] = String(error); }
      }
      console.log(JSON.stringify(all));`,
    );
    const run = spawnSync('node', ['run.mjs'], { cwd: fixture.dir, encoding: 'utf8' });
    expect(run.stderr).toBe('');
    return JSON.parse(run.stdout);
  }

  function expectParity(all: Record<string, string>) {
    expect(all.source).toBeString();
    for (const name of Object.keys(targets)) expect([name, all[name]]).toEqual([name, all.source]);
  }

  for (const [name, source] of Object.entries(cases)) {
    test(name, async () => {
      expectParity(
        await outputs({
          'entry.js': `globalThis.DONE = (async () => { const R = (...a) => { globalThis.OUT = JSON.stringify(a); };${source}\n})();\nexport {};`,
        }),
      );
    });
  }

  for (const [name, files] of Object.entries(programs)) {
    test(name, async () => expectParity(await outputs(files)));
  }

  test('a namespace of an external package can be re-exported by name', async () => {
    const fixture = await createFixture({
      'entry.mjs': "import { Lib } from './lib.mjs';\nconsole.log(Lib.sep, typeof Lib.join);",
      'lib.mjs': "import * as Lib from 'node:path';\nexport { Lib };",
    });
    cleanup = fixture.cleanup;
    for (const format of ['esm', 'cjs']) {
      const output = format === 'esm' ? 'out.mjs' : 'out.cjs';
      const result = await runZntcInDir(fixture.dir, [
        '--bundle',
        'entry.mjs',
        '--platform=node',
        `--format=${format}`,
        '--external:node:path',
        '-o',
        output,
      ]);
      expect(result.stderr).not.toContain('error');
      const run = spawnSync('node', [output], { cwd: fixture.dir, encoding: 'utf8' });
      expect([run.stderr, run.stdout]).toEqual(['', '/ function\n']);
    }
  });

  test('a package has a function with the name of a runtime helper', async () => {
    const fixture = await createFixture({
      'entry.mjs': "import use from './use.cjs';\nconsole.log(use([1, 2]).join());",
      'use.cjs':
        "const { __values } = require('./tslib.mjs');\nconst { twice } = require('./list.mjs');\n" +
        'module.exports = (list) => [...twice(list), typeof __values];',
      'tslib.mjs': 'export function __values(o) { return o[Symbol.iterator](); }',
      'list.mjs':
        'export function twice(list) { const out = []; for (const x of list) out.push(x * 2); return out; }',
    });
    cleanup = fixture.cleanup;
    const args = ['--platform=node', '--format=esm', '--target=es5', '-o', 'out.mjs'];
    const result = await runZntcInDir(fixture.dir, ['--bundle', 'entry.mjs', ...args]);
    expect(result.exitCode, result.stderr).toBe(0);
    const run = spawnSync('node', ['out.mjs'], { cwd: fixture.dir, encoding: 'utf8' });
    expect([run.stderr, run.stdout]).toEqual(['', '2,4,function\n']);
  });

  test('a function in the head of a loop reads the variable of the loop', async () => {
    const source = `
      const x = 1, out = [];
      let saved;
      const read = () => { try { return saved(); } catch (error) { return error.name; } };
      for (const x of ((saved = () => x), [2, 3])) out.push(() => x);
      out.push(read());
      for (const { x } of ((saved = () => x++), [{ x: 4 }])) out.push(() => x);
      out.push(read());
      for (const x in ((saved = () => typeof x), { a: 5 })) { function name() { return typeof x; } out.push(name, () => x); }
      out.push(read(), x);
      console.log(out.map((value) => (typeof value === 'function' ? value() : value)).join());`;
    const fixture = await createFixture({ 'entry.mjs': source });
    cleanup = fixture.cleanup;
    for (const [target, ...form] of [['es5'], ['es5', '--bundle'], ['es2015', '--bundle']]) {
      const args = [...form, 'entry.mjs', `--target=${target}`, '-o', 'out.mjs'];
      const result = await runZntcInDir(fixture.dir, args);
      expect(result.exitCode, result.stderr).toBe(0);
      const run = spawnSync('node', ['out.mjs'], { cwd: fixture.dir, encoding: 'utf8' });
      const expected = '2,3,ReferenceError,4,ReferenceError,string,a,ReferenceError,1\n';
      expect([target, form, run.stderr, run.stdout]).toEqual([target, form, '', expected]);
    }
  });

  // Files that are lowered without a bundle.
  const alone: Record<string, string> = {
    'a default export without a name next to functions in functions': `
      export default class { static n = 1; }
      async function later() { { function inner() { return 2; } return inner(); } }
      later().then((value) => console.log(value));`,
    'a default value and a dropped statement next to an async function': `
      (async () => { function inner() { return 3; } console.log(inner()); })();
      export default 0;
      export {};`,
  };
  for (const [name, source] of Object.entries(alone)) {
    test(`on its own: ${name}`, async () => {
      const fixture = await createFixture({ 'entry.mjs': source });
      cleanup = fixture.cleanup;
      const node = (file: string) => {
        const run = spawnSync('node', [file], { cwd: fixture.dir, encoding: 'utf8' });
        return [run.stderr, run.stdout];
      };
      const expected = node('entry.mjs');
      expect(expected[1]).not.toBe('');
      for (const target of ['es5', 'es2015']) {
        const args = ['entry.mjs', `--target=${target}`, '-o', 'out.mjs'];
        const result = await runZntcInDir(fixture.dir, args);
        expect(result.exitCode, result.stderr).toBe(0);
        expect([target, ...node('out.mjs')]).toEqual([target, ...expected]);
      }
    });
  }

  test('loops, blocks and patterns behind an await of the module', async () => {
    const source = `
      export let n = 0;
      const log = [], reads = [];
      { const [first] = [1]; log.push(first); }
      await 0;
      n = 5;
      { const [second] = [2]; log.push(second); }
      for (let i = 0; i < 3; i++) { if (i === 1) continue; let read = () => i; reads.push(read); }
      outer: for (const x of [1, 2, 3]) {
        for (const y of [1, 2]) { if (y > 1) continue outer; if (x > 2) break outer; reads.push(() => x * 10 + y); }
      }
      try {
        do { function inner() { return m; } const { a, ...rest } = { a: 1, b: 2 }; reads.push(() => [a, rest.b, inner()]); } while (0);
        throw new Error('caught');
      } catch (error) { log.push(error.message); }
      switch (n) { case 5: const { c } = { c: 3 }; reads.push(() => c); }
      for await (const z of [Promise.resolve(7)]) reads.push(() => z);
      const m = 4;
      export function total() { return n + m; }
      let late; try { late = reads.map((read) => String(read())); } catch (error) { late = error.name; }
      console.log(JSON.stringify([log, late, total()]));`;
    const fixture = await createFixture({ 'entry.mjs': source });
    cleanup = fixture.cleanup;
    const node = (file: string) => {
      const run = spawnSync('node', [file], { cwd: fixture.dir, encoding: 'utf8' });
      return [run.stderr, run.stdout];
    };
    const expected = node('entry.mjs');
    expect(expected).toEqual(['', expect.stringContaining('caught')]);
    for (const target of ['es5', 'es2015', 'es2021']) {
      const args = ['--bundle', 'entry.mjs', '--platform=node', '--format=esm'];
      args.push(`--target=${target}`, '-o', 'out.mjs');
      const result = await runZntcInDir(fixture.dir, args);
      expect(result.exitCode, result.stderr).toBe(0);
      expect([target, ...node('out.mjs')]).toEqual([target, ...expected]);
    }
  });
});
