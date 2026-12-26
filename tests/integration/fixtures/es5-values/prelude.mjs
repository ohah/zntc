// Shows a result and the order of everything that was called for it.
export const calls = [];
const show = (v) => {
  if (typeof v === 'function') return 'function ' + v.name;
  if (typeof v !== 'object' || v === null) return Object.is(v, -0) ? '-0' : String(v);
  const keys = Reflect.ownKeys(v).filter((k) => !(Array.isArray(v) && k === 'length'));
  const texts = keys.map((k) => {
    const d = Object.getOwnPropertyDescriptor(v, k);
    const value = 'value' in d ? show(d.value) : (d.get ? 'get' : '') + (d.set ? 'set' : '');
    return String(k) + (d.enumerable ? '' : ' hidden') + ': ' + value;
  });
  return '{' + texts.join(', ') + '}';
};
export const check = (name, run) => {
  calls.length = 0;
  let result;
  try {
    result = show(run());
  } catch (error) {
    result = 'throws ' + error.constructor.name;
  }
  console.log(name + ' = ' + result + ' | ' + calls.join(' '));
};
export const say = (v) => {
  calls.push('say');
  return v;
};
export const thing = (name) => ({
  toString() {
    calls.push(name + '.toString');
    return name;
  },
  valueOf() {
    calls.push(name + '.valueOf');
    return 42;
  },
});
