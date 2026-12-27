import { expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntcInDir } from './helpers';

// A spread call never looks up the callee's "apply" or "call". In arktype the
// function returned by a constructor has a prototype without either method.
const programs = {
  'the invocation helper alone for a literal array': `
    function id(x) { return x; }
    id.apply = undefined;
    console.log(id(...[2]));
  `,
  'a function without Function.prototype': `
    function add(a, b) { 'use strict'; return [this === undefined, a + b]; }
    Object.setPrototypeOf(add, null);
    const values = [2, 3];
    console.log(JSON.stringify(add(...values)));
  `,
  'a callable with throwing getters and shadowed helper names': `
    function read(__suspensionInvoke, Function, Reflect) {
      const f = function (x, y, z) { return x + y + z; };
      for (const name of ['apply', 'call'])
        Object.defineProperty(f, name, { get() { throw Error(name); } });
      return f(1, ...[2], 3) + __suspensionInvoke + Function + Reflect;
    }
    console.log(read(4, 5, 6));
  `,
  'a non-callable with its own apply still evaluates the arguments and throws': `
    const events = [];
    const fake = { apply() { events.push('wrong'); } };
    function values() { events.push('args'); return [1]; }
    try { fake(...values()); } catch (e) { events.push(e.name); }
    console.log(events.join());
  `,
  'a parenthesized method keeps its receiver and evaluation order': `
    const events = [];
    function method(a, b) { events.push(this.n + a + b); }
    method.apply = null;
    const obj = { n: 1, get fn() { events.push('get'); return method; } };
    function receiver() { events.push('receiver'); return obj; }
    function key() { events.push('key'); return 'fn'; }
    function values() { events.push('args'); return [2, 3]; }
    (receiver()[key()])(...values());
    console.log(events.join());
  `,
  'a getter reassigning the receiver binding': `
    function read(v) { return this.n + v; }
    let obj = { n: 2, get fn() { obj = { n: 99 }; return read; } };
    console.log(obj.fn(...[3]), obj.n);
  `,
};
for (const [name, code] of Object.entries(programs)) {
  test('ES5 spread call: ' + name, async () => {
    const fixture = await createFixture({ 'entry.mjs': code });
    try {
      const expected = (await runNode(join(fixture.dir, 'entry.mjs'))).stdout;
      const out = join(fixture.dir, 'out.cjs');
      for (const flags of [[], ['--minify'], ['--bundle', '--format=iife', '--minify']]) {
        const built = await runZntcInDir(fixture.dir, [
          'entry.mjs',
          '--target=es5',
          ...flags,
          '-o',
          out,
        ]);
        expect(built.exitCode, built.stderr).toBe(0);
        expect((await runNode(out)).stdout, flags.join(' ')).toBe(expected);
      }
    } finally {
      await fixture.cleanup();
    }
  });
}

for (const runtime of ['classic', 'automatic']) {
  test('ES5 JSX spread children: ' + runtime + ' preserves the receiver and order', async () => {
    const factory = `
      function createElement(tag, props, first, second, third, last) {
        'use strict';
        console.log(this === ${runtime === 'classic' ? 'React' : 'undefined'}, tag, first, second, third, last);
      }
      Object.defineProperty(createElement, 'apply', { get() { throw Error('read apply'); } });
    `;
    const fixture = await createFixture({
      'entry.jsx': `
        ${runtime === 'classic' ? factory + 'const React = {createElement};' : ''}
        const props = {id: 'p'};
        const items = [2, 3];
        const result = <div {...props} key="k">{1}{...items}{4}</div>;
      `,
      'node_modules/react/package.json': '{"name":"react","type":"module","main":"index.js"}',
      'node_modules/react/index.js': factory + 'export {createElement};',
      'node_modules/react/jsx-runtime.js':
        'export const jsxs = () => { throw Error("fallback"); };',
    });
    try {
      const out = join(fixture.dir, 'out.cjs');
      for (const flags of [[], ['--minify']]) {
        const built = await runZntcInDir(fixture.dir, [
          'entry.jsx',
          '--bundle',
          '--format=iife',
          '--target=es5',
          '--jsx=' + runtime,
          ...flags,
          '-o',
          out,
        ]);
        expect(built.exitCode, built.stderr).toBe(0);
        const result = await runNode(out);
        expect(result.stderr).toBe('');
        expect(result.stdout.trim()).toBe('true div 1 2 3 4');
      }
    } finally {
      await fixture.cleanup();
    }
  });
}
