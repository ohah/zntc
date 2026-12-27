// Decorator output can save a closure in a computed key. It must use
// the same private storage as the class, even in a returned class expression.
const order = [];
const log = (key) => (order.push(key), key);
class Base {}
function make(value) {
  let read;
  return class C extends (log('extends'), Base) {
    static {
      log('static');
    }
    [((read = (object) => [object.#value, object.#method(), object.#getter, #value in object]),
    log('field'))] = 5;
    #value = value;
    #method() {
      return this.#value * 2;
    }
    get #getter() {
      return this.#value + 1;
    }
    [log('method')]() {
      return read(this);
    }
  };
}
const A = make(7);
const B = make(9);
console.log(JSON.stringify([new A().method(), new B().method(), new A().field, order]));

let get;
class WithStatics {
  static #value = 3;
  static #method() {
    return 4;
  }
  [((get = () => [WithStatics.#value, WithStatics.#method()]), 'x')]() {
    return get();
  }
}
console.log(new WithStatics().x().join());

class Outer {
  #value = 'outer';
  test() {
    let read;
    class Inner {
      #own = 'inner';
      [((read = (o) => [o.#own, this.#value]), 'get')]() {
        return read(this);
      }
    }
    return new Inner().get();
  }
}
console.log(new Outer().test().join());

// A named expression keeps its own binding after minification.
let call;
const D = class Local {
  #method() {
    return 13;
  }
  [((call = (o) => o.#method()), 'method')]() {}
};
console.log(call(new D()));
let self;
const E = class Local {
  static value = 23;
  [((self = () => Local.value), 'field')] = 8;
};
console.log(self(), new E().field);

// All constructors run after the last iteration. Each one keeps the field
// name and the private binding from its own class evaluation.
const reads = [];
const classes = [];
let index = 0;
while (++index <= 3) {
  class Declared {
    #x = 'd';
    [(reads.push((o) => o.#x), 'd' + index)] = 10;
  }
  classes.push(Declared);
  classes.push(
    class {
      #x = 'e';
      [(reads.push((o) => o.#x), 'e' + index)] = 20;
    },
  );
}
console.log(
  JSON.stringify(
    classes.map((Type, i) => {
      const value = new Type();
      return [reads[i](value), Object.keys(value)];
    }),
  ),
);
