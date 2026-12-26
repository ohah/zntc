import { calls, check, say } from './prelude.mjs';
// What a class defines, in which order, under which names, and what can be seen of it.
const describe = (o) =>
  Reflect.ownKeys(o).map((k) => {
    const d = Object.getOwnPropertyDescriptor(o, k);
    const what = 'value' in d ? [d.value?.name ?? d.value, d.writable] : [d.get?.name, d.set?.name];
    return [String(k), ...what, d.enumerable, d.configurable].join(' ');
  });
const members = (C, own = ['length', 'name', 'prototype', 'arguments', 'caller']) => [
  describe(C.prototype).filter((x) => !x.startsWith('constructor ')),
  describe(C).filter((x) => !own.some((k) => x.startsWith(k + ' '))),
];
const key = Symbol('key');
check('kinds', () =>
  members(
    class {
      a() {}
      'b c'() {}
      7() {}
      0x10() {}
      get d() {
        return 1;
      }
      set d(v) {}
      get e() {
        return 1;
      }
      set f(v) {}
      async g() {}
      *h() {}
      async *i() {}
      static j() {}
      static get k() {
        return 1;
      }
      static async l() {}
      delete() {}
      [key]() {}
      get [say('m')]() {
        return 1;
      }
      static ['n' + 1]() {}
    },
  ),
);
check('the later of one name wins', () => {
  class A {
    get a() {
      return 'getter';
    }
    a() {
      return 'method';
    }
    b() {
      return 'method';
    }
    get b() {
      return 'getter';
    }
    get c() {
      return 'first';
    }
    c() {}
    set c(v) {}
    d() {
      return 1;
    }
    ['d']() {
      return 2;
    }
    d() {
      return 3;
    }
    static e() {
      return 1;
    }
    static get e() {
      return 2;
    }
  }
  const x = new A();
  return [typeof x.a, x.b, x.c, x.d(), A.e, members(A)];
});
check('names with a meaning of their own', () => {
  class A {
    __proto__() {
      return 'method';
    }
    toString() {
      return 'string';
    }
    hasOwnProperty() {
      return 'own';
    }
    get constructorName() {
      return 'c';
    }
    static name() {
      return 'static name';
    }
    static length() {
      return 'static length';
    }
    static toString() {
      return 'static string';
    }
  }
  const x = new A();
  return [x.__proto__(), String(x), x.hasOwnProperty(), A.name(), A.length(), String(A)];
});
check('keys are computed in order', () => {
  class A {
    [say('a')]() {}
    static [say('b')]() {}
    get [say('c')]() {
      return 1;
    }
    [say('d')] = 1;
    e() {}
  }
  return members(A);
});
check('a key that throws', () => {
  class A {
    a() {}
    [say(null).x]() {}
    b() {}
  }
  return A;
});
check('before static fields', () => {
  class A {
    static first = [typeof this.late, typeof this.prototype.after, this.get];
    static late() {}
    after() {}
    static get get() {
      return 'got';
    }
    static {
      calls.push(typeof this.late);
    }
  }
  return A.first;
});
check('super', () => {
  class A {
    a() {
      return 'A.a';
    }
    get b() {
      return 'A.b ' + this.own;
    }
    set b(v) {
      calls.push('A.b=' + v);
    }
    static s() {
      return 'A.s';
    }
  }
  class B extends A {
    own = 'own';
    a() {
      return super.a() + ' B.a';
    }
    get b() {
      return super.b + ' B.b';
    }
    set b(v) {
      super.b = v + '!';
    }
    static s() {
      return super.s() + ' B.s';
    }
    later() {
      return () => super.a();
    }
  }
  const x = new B();
  x.b = 'v';
  return [x.a(), x.b, B.s(), x.later()()];
});
check('setters', () => {
  class A {
    set a(v = 'default') {
      calls.push('a=' + v);
    }
    set b([x, y]) {
      calls.push('b=' + x + y);
    }
    set c({ x }) {
      calls.push('c=' + x);
    }
    get a() {
      return 'got';
    }
  }
  const x = new A();
  x.a = undefined;
  x.b = [1, 2];
  x.c = { x: 3 };
  return [x.a, members(A)];
});
check('a method and a variable of one name', () => {
  const read = () => 'outer';
  class A {
    read() {
      return read();
    }
    static of() {
      return typeof of;
    }
  }
  return [new A().read(), A.of()];
});
check('subclasses of built-ins', () => {
  class L extends Array {
    get last() {
      return this[this.length - 1];
    }
    sum() {
      return this.reduce((a, b) => a + b, 0);
    }
    static make(...v) {
      return L.from(v);
    }
  }
  const l = L.make(1, 2, 3);
  return [l.last, l.sum(), l instanceof L, l.map((x) => x * 2).sum()];
});
check('an expression with a name', () => {
  const B = class A {
    static self() {
      return A === B;
    }
    name() {
      return A.name;
    }
  };
  return [B.self(), new B().name()];
});
