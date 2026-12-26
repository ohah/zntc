import { check, thing } from './prelude.mjs';
// What the output needs of Object, Reflect and Function was read before the program changed it.
const a = thing('a'),
  b = thing('b'),
  src = { s: 1 };
const work = () => {
  const [x, y] = new Set([1, 2]);
  class C {
    [a] = x;
    b = y;
  }
  return { ...src, ...new C(), x, [b]: `${y}` };
};
const names = [
  'defineProperty',
  'getOwnPropertyDescriptor',
  'getOwnPropertyNames',
  'getOwnPropertySymbols',
  'create',
  'keys',
];
const saved = names.map((name) => Object[name]);
const { ownKeys } = Reflect;
const { call, apply, bind } = Function.prototype;
const broken = () => {
  throw new Error('changed');
};
let result;
try {
  for (let i = 0; i < names.length; i++) Object[names[i]] = broken;
  Reflect.ownKeys = broken;
  Function.prototype.call = Function.prototype.apply = Function.prototype.bind = broken;
  Object.prototype.get = broken;
  Object.prototype.writable = false;
  Object.prototype.enumerable = false;
  try {
    result = work();
  } catch (error) {
    result = String(error);
  }
} finally {
  delete Object.prototype.get;
  delete Object.prototype.writable;
  delete Object.prototype.enumerable;
  for (let i = 0; i < names.length; i++) Object[names[i]] = saved[i];
  Reflect.ownKeys = ownKeys;
  Function.prototype.call = call;
  Function.prototype.apply = apply;
  Function.prototype.bind = bind;
}
check('work', () => result);
