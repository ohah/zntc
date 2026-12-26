import { calls, check, say, thing } from './prelude.mjs';
const a = thing('a'),
  b = thing('b');
check('converted before the value', () => ({ [a]: say(1) }));
check('several', () => ({ [a]: 1, [b]: 'text', [5]: 2 }));
check('the value sees the conversion', () => {
  let v = 1;
  const k = {
    toString() {
      v = 2;
      return 'k';
    },
  };
  return { [k]: v };
});
check('functions', () => ({ [a]: () => {}, [b]() {} }));
check('constants', () => ({
  [1]: 'one',
  ['a b']: () => {},
  [0x10]: 2,
  c: 3,
  [1e3]: 4,
  [-1]: 6,
  [-0]: 7,
  ['1']: 5,
}));
check('constants and a prototype', () => {
  const o = { ['a']: 2, __proto__: { b: 3 } };
  return [Object.keys(o).join(), o.b];
});
check('symbols', () => ({ [Symbol.iterator]: 1, [say('m')]: say('n') }));
check('__proto__', () => Object.keys({ ['__proto__']: 1 }).join());
check('converts to a symbol', () => ({ [{ [Symbol.toPrimitive]: () => Symbol.iterator }]: 1 }));
class Fields {
  [a] = 1;
  [say('f')] = say('v');
  [5] = 3;
  static [b] = 2;
}
check('fields', () => new Fields());
check('fields of the next object', () => new Fields());
check('static fields', () => Fields.b);
check('a field does not call a setter', () => {
  class B {
    set x(v) {
      calls.push('set');
    }
  }
  return new (class extends B {
    x = 1;
  })();
});
