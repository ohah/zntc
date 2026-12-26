import { calls, check } from './prelude.mjs';
const iterable = (length, o) => {
  let i = 0;
  const iterator = {
    get next() {
      calls.push('get-next');
      return () => {
        calls.push('next');
        if (o.throwAt === i) throw new RangeError();
        if (o.noObject === i) return 1;
        return {
          get done() {
            calls.push('done');
            return i >= length;
          },
          get value() {
            calls.push('value');
            if (o.valueThrows === i) throw new RangeError();
            return i++;
          },
        };
      };
    },
  };
  if (!o.noReturn)
    Object.defineProperty(iterator, 'return', {
      get() {
        calls.push('get-return');
        if ('returns' in o) return o.returns;
        return function () {
          calls.push('return', this === iterator);
          if (o.returnThrows) throw new EvalError();
          return 'result' in o ? o.result : {};
        };
      },
    });
  return {
    [Symbol.iterator]() {
      calls.push('open');
      return o.noIterator ? 3 : iterator;
    },
  };
};
const kinds = {
  good: {},
  'throws at once': { throwAt: 0 },
  'throws later': { throwAt: 1 },
  'gives no object': { noObject: 1 },
  'value throws': { valueThrows: 1 },
  'no return': { noReturn: 1 },
  'return is null': { returns: null },
  'return is a number': { returns: 5 },
  'return throws': { returnThrows: 1 },
  'return gives a number': { result: 7 },
  'no iterator': { noIterator: 1 },
};
for (const [kind, o] of Object.entries(kinds))
  for (const length of [0, 1, 2, 5]) {
    const name = kind + ', ' + length;
    check(name + ' []', () => {
      const [] = iterable(length, o);
    });
    check(name + ' [x]', () => {
      const [x] = iterable(length, o);
      return x;
    });
    check(name + ' [x, y]', () => {
      const [x, y] = iterable(length, o);
      return [x, y];
    });
    check(name + ' [, y]', () => {
      const [, y] = iterable(length, o);
      return y;
    });
    check(name + ' [x, ...y]', () => {
      const [x, ...y] = iterable(length, o);
      return [x, y];
    });
    check(name + ' [x, y = throws]', () => {
      const [
        x,
        y = (() => {
          throw new URIError();
        })(),
      ] = iterable(length, o);
      return [x, y];
    });
    check(name + ' assigned', () => {
      let x, y;
      [x, y] = iterable(length, o);
      return [x, y];
    });
  }
