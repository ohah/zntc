import { afterEach, describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { createFixture, runZntc } from './helpers';

// An assignment whose right side suspends is split by the ES5 state machine into a read
// before the `await` and a write after it. Both halves have to lower their target like an
// assignment that does not suspend: renamed block bindings, TDZ checks, private fields,
// `super` and class self names. Node runs the source natively for the expected output.
const targets = `const out = [];
const log = (name, value) => (out.push(name), value);
class Base { get x() { return 3; } set x(value) { this.y = value; } call(value) { return this.tag + value; } }
class Box extends Base {
  #field = 1; #stored = 1; tag = 'T';
  static #shared = 1;
  get #pair() { return this.#stored; }
  set #pair(value) { this.#stored = value * 2; }
  #method(value) { return this.tag + value; }
  #callable = function (value) { return this.tag + value; };
  async fields() {
    this.#field = await 5; this.#field += await 2; this.#field **= await 2; this.#field ??= await 9;
    this.#pair = await 5; this.#pair += await 1; this.#pair &&= await 4;
    Box.#shared = await 5; Box.#shared += await 1;
    return [this.#field, this.#pair, Box.#shared];
  }
  async supers() {
    super.x = await 5;
    const first = this.y;
    super.x += await 2;
    return [first, this.y, super[await 'x'], super.call(await 1), super[await 'call'](await 2), super.call?.(await 3)];
  }
  static async members(box) {
    (await box).#field = 3; (await box).#field += 3; (await box).#field++;
    return [(await box).#field, (await box).#method(await 1), (await box).#method(2),
      box.#callable(await 3), box.#callable?.(await 4), box?.#callable(await 5)];
  }
}
async function blocks() {
  let step = 'outer';
  { let step = 1; step = await 2; out.push(step); step += await 3; out.push(step); step ||= await 4; step = null; step ??= await 6; out.push(step); }
  const reads = [];
  for (let i = 0; i < 3; i++) { let value; value = await i; reads.push(() => value + i); }
  { let a, b; [a, b] = await [1, 2]; ({ a, b: b = 9 } = await { a: 4 }); out.push(a, b); }
  return [step, reads.map((read) => read())];
}
async function order() {
  const target = { get x() { return log('get', 1); }, set x(value) { log('set' + value); } };
  const key = { toString() { return log('key', 'x'); } };
  target[key] += await log('right', 2);
}
async function failures() {
  const names = [];
  try { late = await 1; let late; } catch (error) { names.push(error.name); }
  try { early += await 1; let early = 1; } catch (error) { names.push(error.name); }
  { const fixed = 1; try { fixed = await 1; } catch (error) { names.push(error.name); } }
  try { for (let v of ((v += await log('unreached', 1)), [])) { } } catch (error) { names.push(error.name); }
  try { for (let v of ((v = await log('evaluated', 1)), [])) { } } catch (error) { names.push(error.name); }
  return names;
}
function* yields() { let x = 1; for (let x = 0; x < 2; x++) { let y = x; y = yield x; out.push(y); } return x; }
const loaded = async () => typeof (await import(await 'node:path')).join;
(async () => {
  const box = new Box();
  out.push(await box.fields(), await box.supers(), await Box.members(box), await blocks());
  await order();
  out.push(await failures(), await loaded());
  const it = yields(); it.next(); it.next('a'); out.push(it.next('b').value);
  console.log(JSON.stringify(out));
})();
`;

const jsx = `const seen = [];
const log = (name, value) => (seen.push(name), value);
const React = { Fragment: 'F', createElement: (type, props, ...children) => ({ type, props, children }) };
async function render() {
  return <a k={log('k', 0)} x={await log('x', 1)} {...await log('spread', { q: 2 })} z={log('z', 3)}>
    text{log('first', 4)}{await log('second', 5)}<b y={await log('nested', 6)} />
    <>{log('third', 7)}{await log('fourth', 8)}</>{...await log('many', [9])}<i>{log('last', 10)}</i>
  </a>;
}
render().then((tree) => console.log(JSON.stringify(tree), seen.join()));
`;

const variants = [
  ['--target=es2015'],
  ['--target=es5'],
  ['--target=es5', '--minify'],
  ['--target=es5', '--bundle', '--platform=node'],
  ['--target=es5', '--bundle', '--platform=node', '--minify'],
];

describe('assignments and operands that suspend', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  async function build(file: string, source: string, args: string[]) {
    const created = await createFixture({ [file]: source });
    cleanup = created.cleanup;
    const out = join(created.dir, 'out.mjs');
    const result = await runZntc([join(created.dir, file), ...args, '-o', out]);
    expect(result.exitCode, result.stderr).toBe(0);
    const run = spawnSync('node', [out], { encoding: 'utf8' });
    expect(run.status, run.stderr).toBe(0);
    return { dir: created.dir, stdout: run.stdout };
  }

  for (const args of variants) {
    test(`every target kind: ${args.join(' ')}`, async () => {
      const { dir, stdout } = await build('entry.mjs', targets, args);
      const native = spawnSync('node', [join(dir, 'entry.mjs')], { encoding: 'utf8' });
      expect(native.status, native.stderr).toBe(0);
      expect(stdout).toBe(native.stdout);
    });

    test(`JSX attributes and children: ${args.join(' ')}`, async () => {
      const native = await build('entry.jsx', jsx, ['--target=esnext']);
      await cleanup?.();
      const lowered = await build('entry.jsx', jsx, args);
      expect(lowered.stdout).toBe(native.stdout);
    });
  }
});
