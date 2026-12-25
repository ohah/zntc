import { describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// The name of a class cannot be read before the class exists, and its keys are evaluated before.
const cases: Record<string, string> = {
  'method of an expression': 'var B = class C { [C](){} };',
  'method of a declaration': 'class D { [D](){} }',
  'static method': 'var B = class C { static [C.x](){} };',
  'getter and setter': 'var B = class C { get [C.x](){ return 1 } set [C.x](v){} };',
  'async generator': 'var B = class C { async *[C.x](){} };',
  typeof: 'var B = class C { [typeof C](){} };',
  assignment: "var B = class C { [(C = log('value'))](){} };",
  'compound assignment': "var B = class C { [(C += log('never'))](){} };",
  update: 'var B = class C { [C++](){} };',
  'static field of a declaration': 'class D { static [D.x] = 1 }',
  'field of a declaration': 'class D { [D.x] = 1 }',
  'field next to a variable of that name':
    "var C = { x: 'outer' }; var B = class C { static [C.x] = 1 };",
  'order of evaluation': "var B = class C { [log('first')](){} [C](){} [log('never')](){} };",
};
const valid = `
  class A { [(() => 'late')()](){ return A } static [log('b')] = 1; self = A }
  log(new A().late() === A, A.b === undefined, new A().self === A);
  let read; var B = class C { [(read = () => C, 'm')](){} }; log(read() === B);
  var C = { x: 'outer' }; var U = class { [C.x](){} static [C.x] = 1 }; log(Object.keys(U));
`;

describe('a class that reads its own name in a computed key', () => {
  for (const target of ['esnext', 'es2021', 'es2015', 'es5']) {
    for (const bundle of [[], ['--bundle', '--platform=node', '--format=cjs', '--minify']]) {
      test(`--target=${target} ${bundle[0] ?? ''}`, async () => {
        const tests = Object.entries(cases).map(
          ([name, code]) =>
            `(function () { try { ${code} log('no error') } catch (e) { log(${JSON.stringify(name)}, e.name) } })();`,
        );
        const { dir, cleanup } = await createFixture({
          'in.cjs': `function log(...a) { console.log(...a); return a[0] }\n${tests.join('\n')}\n(function () {${valid}})();`,
        });
        try {
          const out = join(dir, 'out.cjs');
          const args = [join(dir, 'in.cjs'), `--target=${target}`, ...bundle, '-o', out];
          const built = await runZntc(args);
          expect(built.exitCode, built.stderr).toBe(0);
          const source = await runNode(join(dir, 'in.cjs'));
          expect((await runNode(out)).stdout).toBe(source.stdout);
        } finally {
          await cleanup();
        }
      });
    }
  }
});
