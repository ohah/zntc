// `arguments` next to parameters that a target has to rewrite. Every program runs in Node as it is and
// after the build, and both have to print the same.
import { expect, test } from 'bun:test';
import { join } from 'node:path';
import { type BuildOptions, build } from '@zntc/core';
import { createFixture, runNode } from './helpers';

/** Parameters, and what the function is called with. */
const parameters: [list: string, call: string][] = [
  ['x', '1, 2'],
  ['a = 1', 'undefined, 2, 3'],
  ['{ a = 1 }', '{}, 2'],
  ['{ a: { b = 2 } = {} } = {}', 'undefined, 5'],
  ['{ a, ...r }', '{ a: 1, b: 2 }, 9'],
  ['[a, ...r]', '[1, 2, 3], 9'],
  ['...m', '1, 2, 3'],
  ['a = 1, ...m', 'undefined, 2, 3'],
  ['{ a = 1 }, ...m', '{}, 2, 3'],
  ['{ a = 1, ...r }, ...m', '{ b: 2 }, 3'],
  ['[a = 4, ...r], ...m', '[undefined, 2], 3, 4'],
  ['{ a, ...r } = { a: 7, z: 1 }, ...m', 'undefined, 3'],
  ['a = arguments.length, ...m', 'undefined, 2, 3'],
  ['{ a = arguments.length }, ...m', '{ k: 1 }, 2, 3'],
  ['a, ...[b, c = 3]', '1, 2'],
];
const bodies = [
  'return [arguments.length, typeof arguments[0]];',
  'return (() => [arguments.length, arguments[1]])();',
  'return ((q = arguments.length) => [q, arguments.length])();',
  'return [arguments.length, typeof a === "undefined" ? 0 : a, typeof m === "undefined" ? 0 : m];',
  'function g() { return arguments.length; } return [g(1), arguments.length];',
  'const copy = [].slice.call(arguments, 1); return [copy.length, arguments.length];',
];
type Form = (list: string, body: string, call: string) => string;
const forms: Record<string, Form> = {
  declaration: (list, body, call) => `function f(${list}) { ${body} } out(f(${call}));`,
  expression: (list, body, call) => `const f = function (${list}) { ${body} }; out(f(${call}));`,
  'object method': (list, body, call) => `const o = { m(${list}) { ${body} } }; out(o.m(${call}));`,
  'class method': (list, body, call) =>
    `class C { static m(${list}) { ${body} } } out(C.m(${call}));`,
  constructor: (list, body, call) =>
    `class C { constructor(${list}) { this.v = (() => { ${body} })(); } } out(new C(${call}).v);`,
  'derived constructor': (list, body, call) =>
    `class B { constructor() { this.n = arguments.length; } }
     class C extends B { constructor(${list}) { super(1, 2); this.v = [this.n, (() => { ${body} })()]; } }
     out(new C(${call}).v);`,
  arrow: (list, body, call) =>
    `function w() { const f = (${list}) => { ${body} }; return f(${call}); } out(w(7, 8, 9, 10));`,
  async: (list, body, call) =>
    `async function f(${list}) { await null; ${body} } f(${call}).then(out);`,
  'async method': (list, body, call) =>
    `const o = { async m(${list}) { await null; ${body} } }; o.m(${call}).then(out);`,
  generator: (list, body, call) =>
    `function* f(${list}) { yield 1; ${body} } const i = f(${call}); i.next(); out(i.next().value);`,
  'async generator': (list, body, call) =>
    `async function* f(${list}) { yield 1; ${body} } const i = f(${call}); i.next(); i.next().then((r) => out(r.value));`,
  'async generator method': (list, body, call) =>
    `class C { async *m(${list}) { yield 1; ${body} } } const i = new C().m(${call}); i.next(); i.next().then((r) => out(r.value));`,
};
const targets: Record<string, BuildOptions> = {
  ES5: { target: 'es5' },
  'ES5, minified': { target: 'es5', minify: true },
  ES2015: { target: 'es2015' },
  'ES2017, minified': { target: 'es2017', minify: true },
  'React Native': { platform: 'react-native' },
  'React Native, minified': { platform: 'react-native', minify: true },
};

test.each(Object.entries(forms))(
  '%s',
  async (_, form) => {
    const cases = parameters.flatMap(([list, call]) =>
      bodies.map((body) => form(list, body, call)),
    );
    const fixture = await createFixture({
      'entry.js': `const results = {};
${cases
  .map(
    (code, i) => `(function () { const out = (value) => { results[${i}] = value; }; ${code} })();`,
  )
  .join('\n')}
setTimeout(() => { for (let i = 0; i < ${cases.length}; i++) console.log(i, JSON.stringify(results[i])); }, 20);
`,
    });
    try {
      const entry = join(fixture.dir, 'entry.js');
      const expected = (await runNode(entry)).stdout;
      expect(expected.split('\n')).toHaveLength(cases.length);
      for (const [target, options] of Object.entries(targets)) {
        const result = await build({
          platform: 'node',
          format: 'cjs',
          ...options,
          entryPoints: [entry],
          write: false,
          logLevel: 'silent',
        });
        expect(result.errors, target).toEqual([]);
        const output = join(fixture.dir, 'out.cjs');
        await Bun.write(output, result.outputFiles![0].text);
        expect((await runNode(output)).stdout, target).toBe(expected);
      }
    } finally {
      await fixture.cleanup();
    }
  },
  60_000,
);
