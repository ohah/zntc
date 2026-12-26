// An async function and a generator have no `new.target`, and a constructor has it before `super()`, too.
// `new.target` is undefined in the value of a field and in its arrow functions, and has its own value in
// every function and class that the field creates. Fields move into a constructor, which has another one.
import { expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

const PROGRAM = `
  class Base { constructor() { this.made = new.target.name.length; } }
  class Named { constructor() { this.own = new.target === Named; } method() { return new.target; } }
  class Derived extends Base { value = new.target; arrow = () => new.target; later = async () => new.target; method = { m() { return new.target; } };
    constructor() { super(); this.inside = async () => new.target === Derived; } }
  class Plain { value = new.target; arrow = () => new.target; later = async () => { await 0; return (() => new.target)(); };
    made = new (class { constructor() { this.own = typeof new.target; } })().own; called = function named() { return typeof new.target; };
    named = new Named(); deep = new (class { inner = class { constructor() { this.own = typeof new.target; } }; })(); static arrow = () => new.target; }
  async function wait() { return new.target; } function* steps() { yield new.target; }
  class Early extends Base { constructor() { const own = new.target === Early; super(); this.own = own; } }
  const derived = new Derived(), plain = new Plain(); new Named().method();
  Promise.all([derived.later(), derived.inside(), plain.later(), wait(), [...steps()][0], new Early().own]).then((late) => console.log([...late, derived.made, derived.value, derived.arrow(),
    derived.method.m(), plain.value, plain.arrow(), plain.made, plain.called(), typeof new plain.called(), plain.named.own, new plain.deep.inner().own,
    Plain.arrow()].map(String).join()));`;

test.each([
  ['--target=es5'],
  ['--target=es2015'],
  ['--target=chrome47'],
  ['--target=es2021'],
  ['--target=es2022'],
  ['--platform=react-native'],
  ['--platform=react-native', '--rn-version=0.84'],
])('new.target with %s %s', async (...target) => {
  const fixture = await createFixture({ 'index.js': PROGRAM });
  try {
    const execute = (file: string) => {
      const child = spawnSync('node', [join(fixture.dir, file)], { encoding: 'utf8' });
      return child.stderr + child.stdout;
    };
    const flags = ['--bundle', 'index.js', '--format=iife', ...target, '-o', 'out.js'];
    const built = await runZntcInDir(fixture.dir, flags);
    expect(built.exitCode, built.stderr).toBe(0);
    expect(execute('index.js')).toContain('undefined,true,undefined,undefined,undefined,true,7,');
    expect(execute('out.js')).toBe(execute('index.js'));
  } finally {
    await fixture.cleanup();
  }
});
