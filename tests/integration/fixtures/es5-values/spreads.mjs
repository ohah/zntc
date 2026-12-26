import { calls, check, say } from './prelude.mjs';
const src = {
  s: 1,
  get g() {
    calls.push('getter');
    return 2;
  },
};
check('in front', () => ({ ...src, x: 1, y: say(2), z() {}, [say('k')]: 3, 'q-r': 4, 7: 1, 3: 2 }));
check('between', () => ({ a: 1, ...src, s: 5, ...{ s: 6, t: 7 }, u: 8, a: 9 }));
check('a pair behind it', () => {
  const o = {
    ...src,
    get p() {
      return 1;
    },
    set p(v) {
      calls.push('set ' + v);
    },
  };
  o.p = 5;
  return o;
});
check('the halves apart', () => {
  const o = {
    ...src,
    get p() {
      return 1;
    },
    q: 1,
    set p(v) {},
  };
  return [o.p, o.q];
});
check('accessors are read', () => ({
  ...{
    set x(v) {},
    get w() {
      return 1;
    },
  },
  l: 0,
}));
check('the prototype', () => {
  const o = { ...src, __proto__: { inherited: 1 }, own: 2 };
  return [o.inherited, Object.keys(o).join()];
});
check('a key called __proto__', () => Object.keys({ ...src, ['__proto__']: 6 }).join());
check('super', () => {
  const o = {
    ...src,
    m() {
      return super.hi();
    },
    n: 1,
    __proto__: { hi: () => 'base' },
  };
  return o.m();
});
check('names', () => ({ ...src, f: function () {}, g: () => {}, h: class {} }));
check('no objects', () => ({ ...null, ...undefined, ...'ab', ...5, l: 1 }));
check('throws in the middle', () => ({
  ...src,
  a: say(1),
  b: (() => {
    throw new RangeError();
  })(),
  c: say(3),
}));
check('symbols', () => ({ ...{ [Symbol.iterator]: 1, a: 2 }, b: 3 }));
check('only own and enumerable ones', () => ({
  ...Object.create(
    { inherited: 1 },
    { hidden: { value: 1 }, shown: { value: 2, enumerable: true } },
  ),
}));
check('proxy', () => ({
  ...new Proxy(
    { x: 1, y: 2 },
    {
      ownKeys(t) {
        calls.push('keys');
        return Reflect.ownKeys(t);
      },
      getOwnPropertyDescriptor(t, k) {
        calls.push('own ' + k);
        return Reflect.getOwnPropertyDescriptor(t, k);
      },
      get(t, k) {
        calls.push('get ' + k);
        return t[k];
      },
    },
  ),
}));
