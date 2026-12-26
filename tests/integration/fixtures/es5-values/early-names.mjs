import { check } from './prelude.mjs';
check('functions and classes', () => {
  const read = () => [early.name, arrow.name, K.name];
  const r = [];
  try {
    read();
  } catch (e) {
    r.push(e.constructor.name);
  }
  const early = function () {},
    arrow = () => {};
  const K = class {};
  r.push(...read());
  return r;
});
check('blocks', () => {
  const r = [];
  {
    const f = () => g;
    try {
      f();
    } catch (e) {
      r.push(e.constructor.name);
    }
    const g = () => {};
    r.push(f());
  }
  {
    const f = () => g;
    try {
      f();
    } catch (e) {
      r.push(e.constructor.name);
    }
    const g = function () {};
    r.push(f());
  }
  for (const i of [1, 2]) {
    const h = () => k;
    try {
      h();
    } catch (e) {
      r.push(e.constructor.name);
    }
    const k = () => i;
    r.push(h(), h()());
  }
  return r;
});
