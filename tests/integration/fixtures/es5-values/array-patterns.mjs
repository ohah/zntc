import { calls, check, say } from './prelude.mjs';
function* gen(...values) {
  try {
    for (const v of values) {
      calls.push('next');
      yield v;
    }
    calls.push('end');
  } finally {
    calls.push('finally');
  }
}
const useState = (v) => [v, function set() {}];
check('state', () => {
  const [s, set] = useState(5);
  let [t] = useState(6);
  return [s, set, t];
});
check('two', () => {
  const [x, y] = gen(1, 2, 3);
  return [x, y];
});
check('too short', () => {
  const [x, y, z] = gen(1);
  return [x, y, z];
});
check('rest', () => {
  const [x, ...y] = gen(1, 2, 3);
  return [x, y];
});
check('hole', () => {
  const [, y] = gen(1, 2, 3);
  return y;
});
check('nothing', () => {
  const [] = gen(1);
});
check('null', () => {
  const [] = null;
});
check('array-like', () => {
  const [x] = { length: 1, 0: 'x' };
  return x;
});
check('string', () => {
  const [x, , ...y] = 'abcd';
  return [x, y];
});
check('defaults', () => {
  const [x = say('d'), { y } = { y: 5 }] = [undefined];
  return [x, y];
});
check('throws', () => {
  const [x, y] = (function* () {
    yield 1;
    throw new RangeError();
  })();
  return [x, y];
});
check('the iterator sees the first name', () => {
  const seen = [];
  function* w() {
    yield 1;
    seen.push(x);
    yield 2;
  }
  const [x, y] = w();
  return [seen, x, y];
});
check('the iterator reads a name too early', () => {
  const seen = [];
  function* w() {
    yield 1;
    try {
      seen.push(y);
    } catch (e) {
      seen.push(e.constructor.name);
    }
    yield 2;
  }
  const [x, y] = w();
  return [seen, x, y];
});
check('swap', () => {
  let x = 1,
    y = 2;
  [x, y] = [y, x];
  return [x, y];
});
check('swap members', () => {
  const l = [1, 2, 3];
  let j = 0;
  [l[j++], l[j++], l[j]] = [l[2], l[0]];
  return l;
});
check('the value of an assignment', () => {
  let x, y;
  const r = ([x, y] = [1, 2, 3]);
  return [r, x, y];
});
check('setters', () => {
  const o = {
    set p(v) {
      calls.push('p' + v);
    },
    set q(v) {
      calls.push('q' + v);
    },
  };
  [o.p, o.q] = [say(1), say(2)];
});
check('assign from a generator', () => {
  let x, y;
  [x, y] = gen(1, 2, 3);
  return [x, y];
});
check('assign from a spread', () => {
  let x, y;
  [x, y] = [...gen(4, 5)];
  return [x, y];
});
check('loops', () => {
  const r = [];
  for (const [k, v] of new Map([
    [1, 2],
    [3, 4],
  ]))
    r.push(() => k + v);
  return r.map((f) => f());
});
check('in the head of a loop', () => {
  const r = [];
  for (let x = 0, y = 1, k = 0; k < 4; k++, [x, y] = [y, x + y]) r.push(x);
  return r;
});
check('parameters', () => (([x, y] = [1, 2], { z } = { z: 3 }) => [x, y, z])());
check('catch', () => {
  try {
    throw [1, 2];
  } catch ([x, y]) {
    return [x, y];
  }
});
check('nested', () => {
  const {
    a: [
      x,
      {
        b: [y],
      },
    ],
  } = { a: [1, { b: [2] }] };
  return [x, y];
});
(async () => {
  const [x, y] = await Promise.all([1, 2]);
  let p = 1,
    q = 2;
  [p, q] = [await q, await p];
  console.log(x, y, p, q);
})();
