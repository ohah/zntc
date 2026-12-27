import { afterEach, describe, expect, test } from 'bun:test';
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { buildAndRunEntries, createFixture, OUTPUT_LAYOUTS, runNode, runZntc } from './helpers';

const FILES: Record<string, string> = {
  'package.json': '{"type":"module"}',
  // Says when it runs, and what is read from it.
  'node_modules/lib/package.json': '{"name":"lib","main":"index.js"}',
  'node_modules/lib/index.js': `
    console.log('lib runs');
    exports.state = (x) => 'state ' + x; exports.effect = (x) => 'effect ' + x; exports.text = 'text';
    exports.short = (x) => 'short ' + x;`,
  'node_modules/react/package.json': '{"name":"react","main":"index.js"}',
  'node_modules/react/index.js': 'exports.version = 1;',
  'node_modules/react/jsx-runtime.js': `
    exports.jsx = (type, props) => type + '(' + (props.children ?? '') + ')';
    exports.jsxs = (type, props) => type + '[' + props.children.join() + ']';`,
  'a.jsx': `
    import { state, text } from 'lib';
    export const A = () => <a>{state('a')}{text}</a>;`,
  'b.jsx': `
    import { state as mine, effect } from 'lib';
    export const B = () => <b>{mine('b')}{effect('b')}</b>;`,
  // The names inside of functions stay clear of the variable of the other file.
  'c.jsx': `
    import { state as given } from 'lib'; import lib, * as all from 'lib';
    export const C = (state, _jsx, a, b, c) => <c>{given(state)}{[_jsx, a, b, c].join()}{lib.text}{all.effect(typeof all)}</c>;`,
  'd.jsx': `
    import { state } from 'lib';
    export const D = () => { const own = state; { const state = 'inner'; return <d>{own(state)}</d>; } };`,
  // `eval` can read the names of the file itself.
  'e.jsx': `
    import { state } from 'lib';
    export const E = (code) => <e>{eval(code)}{state('direct')}</e>;`,
  // This name comes by way of a file that passes it on.
  'passes.js': "import { state } from 'lib'; export { state }; export const own = state('own');",
  'f.jsx': `
    import { state, own } from './passes.js';
    export const F = (effect) => <f>{state(effect)}{own}</f>;`,
  // The first file that imports a member names the variable, here with one letter.
  'g.jsx': "import { short as S } from 'lib'; export const G = () => S('g');",
  'h.jsx': `
    import { short as given } from 'lib';
    export const H = () => { const S = 'own'; const e = 'e'; return given(S + e) };`,
  'entry.js': `
    import { A } from './a.jsx'; import { B } from './b.jsx'; import { C } from './c.jsx';
    import { D } from './d.jsx'; import { E } from './e.jsx'; import { F } from './f.jsx';
    import { G } from './g.jsx'; import { H } from './h.jsx';
    console.log([A(), B(), C('s', 1, 2, 3, 4), D(), E('1 + 1'), F('f'), G(), H()].join(' | '));
    import('./later.jsx').then((m) => console.log(m.later()));`,
  'later.jsx': "import { state } from 'lib'; export const later = () => <l>{state('later')}</l>;",
};
const EXPECTED = [
  'lib runs',
  'a[state a,text] | b[state b,effect b] | c[state s,1,2,3,4,text,effect object] | d(state inner) | e[2,state direct] | f[state f,state own] | short g | short owne',
  'l(state later)',
].join('\n');

describe('members of CommonJS modules that several files import', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  test('a side-effect-free re-export cannot own the shared variable of a split bundle', async () => {
    const created = await createFixture({
      'package.json': '{"type":"module","sideEffects":false}',
      'react.cjs': "exports.useId = function() {return 'react-id';};",
      'use-id.js': "import {useId as r} from './react.cjs';export {r as useId}",
      'menu.js': "import {useId as B} from './use-id.js'; export function menu() {return B()}",
      'button.js':
        "import {useId as token} from './use-id.js'; export function button() {return token()}",
      'index.mjs':
        "import {menu as c} from './menu.js';import {button} from './button.js';console.log(c(), button())",
    });
    cleanup = created.cleanup;
    const entry = join(created.dir, 'index.mjs');
    const expected = (await runNode(entry)).stdout;
    expect(expected).toBe('react-id react-id');
    for (const minify of [false, true]) {
      const out = join(created.dir, minify ? 'minified' : 'plain');
      const built = await runZntc([
        entry,
        '--bundle',
        '--format=esm',
        '--platform=browser',
        '--splitting',
        '--outdir',
        out,
        ...(minify ? ['--minify'] : []),
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      const file = join(out, 'index.js');
      expect((await runNode(file)).stdout).toBe(expected);
      expect(readFileSync(file, 'utf8').match(/\)\.useId\b/g)).toHaveLength(1);
    }
  });

  for (const layout of OUTPUT_LAYOUTS) {
    for (const args of [[], ['--minify'], ['--minify-identifiers'], ['--target=es5']]) {
      test([...layout, ...args].join(' '), async () => {
        const created = await createFixture(FILES);
        cleanup = created.cleanup;
        const build = ['--jsx=automatic', ...args];
        const [printed] = await buildAndRunEntries(created.dir, ['entry.js'], layout, build);
        expect(printed.trim()).toBe(EXPECTED);
        if (layout[0] === 'preserve-modules') return;
        const out = readdirSync(created.dir).find((name) => name.startsWith('out-'))!;
        const text = readdirSync(join(created.dir, out))
          .filter((name) => name.endsWith('.js'))
          .map((name) => readFileSync(join(created.dir, out, name), 'utf8'))
          .join('\n');
        // Neither the names of the members nor the spaces around them are left.
        if (args[0]?.startsWith('--minify'))
          return expect(text).not.toMatch(/var (text|effect|_jsx|S)(\$\d+)? ?=/);
        // One variable for each member in a file. `c.jsx` and `d.jsx` have a `state` inside of
        // a function, `passes.js` exports it, and `eval` could read it.
        const read = (member: string) => text.split(new RegExp(`\\)\\.${member};`)).length - 1;
        if (layout[0] === 'single')
          expect([read('state'), read('jsxs'), read('effect')]).toEqual([5, 2, 1]);
      });
    }
  }
});
