import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// 클래스 본문은 strict 코드가 아닌 파일에서도 strict 다. 객체 없이 부른 async 메서드의 `this` 는 undefined 로 남아야 하고, strict 가 아닌 함수에서는 전역 객체다.
const functions = `
class C {
  async m() { return this; }
  static async s() { return this; }
  async *g() { yield this; }
  arrow() { return async () => this; }
}
const { m, g, arrow } = new C(), { s } = C;
function strict() { 'use strict'; return async function () { return this; }; }
async function sloppy() { return this; }
const o = { async m() { return this; } };
const kind = (value) => value === undefined ? 'undefined' : value === globalThis ? 'global' : typeof value;
`;
const calls = `Promise.all([m(), s(), g().next().then((step) => step.value), arrow()(), strict()(), sloppy(), o.m(), (0, o.m)(), m.call(1)])
  .then((values) => console.log(values.map(kind).join()));`;
const files = {
  'script.cjs': functions + calls,
  'strict.cjs': `'use strict';${functions}${calls}`,
  'module.mjs': `${functions}${calls}\nexport {};`,
  'mixed.mjs': `import { m, s, kind } from './part.cjs';\nconst part = [m, s];\nclass D { async m() { return this; } }\nconst { m: own } = new D();\nconst [first, second] = part;\nPromise.all([first(), second(), own()]).then((values) => console.log(values.map(kind).join()));`,
  'part.cjs': `${functions}exports.m = m; exports.s = s; exports.kind = kind;`,
};

describe('this in async functions', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  const entries = Object.keys(files).filter((name) => name !== 'part.cjs');
  const targets = [
    '--target=es5',
    '--target=es2015',
    '--target=es2016',
    '--target=chrome40',
    '--target=edge12',
    '--target=es2017',
    '--platform=react-native',
  ];
  const forms = ['--format=iife', '--format=iife --minify', '--format=cjs', '--format=esm'];
  test.each(entries.flatMap((entry) => targets.map((target) => [entry, target])))(
    '%s %s',
    async (name, target) => {
      const fixture = await createFixture(files);
      cleanup = fixture.cleanup;
      const entry = join(fixture.dir, name);
      const wanted = (await runNode(entry)).stdout;
      // ES modules are strict as a whole, so a script means something else there.
      for (const form of forms.filter(
        (item) => !item.includes('esm') || (name === 'module.mjs' && !target.includes('native')),
      )) {
        const out = join(fixture.dir, form.includes('esm') ? 'out.mjs' : 'out.cjs');
        const built = await runZntc(['--bundle', entry, target, '-o', out, ...form.split(' ')]);
        expect(built.exitCode, built.stderr).toBe(0);
        expect((await runNode(out)).stdout, form).toBe(wanted);
      }
    },
  );

  test.each(targets.slice(0, 3))('one file, %s', async (target) => {
    const fixture = await createFixture(files);
    cleanup = fixture.cleanup;
    for (const name of ['script.cjs', 'strict.cjs', 'module.mjs'] as const)
      for (const minify of [[], ['--minify']]) {
        const entry = join(fixture.dir, name);
        const out = join(fixture.dir, name.replace('.', '.out.'));
        const built = await runZntc([entry, target, '-o', out, ...minify]);
        expect(built.exitCode, built.stderr).toBe(0);
        expect((await runNode(out)).stdout, name).toBe((await runNode(entry)).stdout);
      }
  });

  test('strict output has no directive for the helper', async () => {
    const fixture = await createFixture(files);
    cleanup = fixture.cleanup;
    for (const [form, count] of [
      ['--format=iife', 1],
      ['--format=esm', 0],
    ] as const) {
      const built = await runZntc([
        '--bundle',
        join(fixture.dir, 'module.mjs'),
        '--target=es2015',
        form,
      ]);
      const helper = built.stdout.slice(0, built.stdout.indexOf('class C'));
      expect(helper.match(/use strict/g)?.length ?? 0, form).toBe(count);
    }
  });
});
