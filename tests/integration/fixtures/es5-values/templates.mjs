import { calls, check, say, thing } from './prelude.mjs';
const a = thing('a'),
  b = thing('b');
let state = 'old',
  i = 1;
const changer = {
  toString() {
    state = 'new';
    i += 10;
    return 'X';
  },
};
check('one', () => `${a}`);
check('no valueOf', () => `${a}-${b}`);
check('order', () => `${say(a)}${say(b)}|${say(1)}`);
check('a later value changes', () => `${changer}${state}${i}${i++}${i}`);
check('primitives', () => `${5}${-0}${null}${undefined}${true}${1 + i}${typeof a}${!a}`);
check('symbol', () => `${Symbol('s')}`);
check('symbol behind an object', () => `${a}${Symbol('s')}${say(b)}`);
check('without prototype', () => `${Object.create(null)}`);
check('hint', () => `${{ [Symbol.toPrimitive]: (hint) => hint }}`);
check('nested', () => `a${`b${a}c`}d`);
check('in a sum', () => 1 + `${a}` + 2);
check('member', () => {
  const o = {
    get x() {
      calls.push('get');
      return a;
    },
  };
  return `${o.x}${o.x}`;
});
check('assigned meanwhile', () => {
  let z = 'before';
  const c = {
    toString() {
      z = 'after';
      return 'c';
    },
  };
  return `${c}${z}`;
});
function* steps() {
  return `${a}${yield 1}${changer}${yield 2}${state}`;
}
check('yield', () => {
  state = 'old';
  const it = steps();
  it.next();
  it.next(b);
  return it.next('end').value;
});
