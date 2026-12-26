import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// 클래스를 담는 자리 × 이름 × 부모 식. `const` 에 담긴 이름 없는 클래스는 이름을 받은 사본으로 낮춰진다.
const places: Record<string, (made: string) => string> = {
  const: (made) => `const X = ${made};`,
  let: (made) => `let X = ${made};`,
  var: (made) => `var X = ${made};`,
  'export const': (made) => `export const X = ${made};`,
  'export default': (made) =>
    `export default ${made}; import * as own from './FILE'; const X = own.default;`,
  'const in a function': (made) => `const X = (() => { const Inner = ${made}; return Inner; })();`,
  'const in a block': (made) => `let X; { const Inner = ${made}; X = Inner; }`,
  assignment: (made) => `let X; X = ${made};`,
  property: (made) => `const holder = { X: ${made} }, X = holder.X;`,
  argument: (made) => `const X = ((given) => given)(${made});`,
};
const bases = [
  'Map',
  'Error',
  'Imported',
  'globalThis.Map',
  '(0, Map)',
  'mixin(Map)',
  'Local',
  'null',
  '',
];
const bodies = [
  '',
  'x = 1; static y = 2; #z = 3; z() { return this.#z; }',
  'constructor(...all) { super(...all); this.made = 1; }',
  '[Symbol.iterator]() { return [].values(); } static [String("key")] = Math.max(1, 2); own = Number("3"); static { this.y = Boolean(1); }',
];

describe('classes and what they extend', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  for (const target of ['--target=es5', '--platform=react-native', '--target=es2021'])
    for (const name of ['', 'Named'])
      test(`${name || 'without a name'}, ${target}`, async () => {
        const files: Record<string, string> = {
          'base.js': 'export class Imported { m() { return 1; } }',
        };
        const all = Object.values(places).flatMap((place) =>
          bases.flatMap((base) =>
            bodies
              .filter((body) => base || !body.includes('super'))
              .map((body) => [place, base, body] as const),
          ),
        );
        all.forEach(([place, base, body], at) => {
          const code = place(`class ${name}${base && ` extends ${base}`} { ${body} }`).replace(
            'FILE',
            `${at}.js`,
          );
          files[`${at}.js`] =
            `import { Imported } from './base.js'; const mixin = (B) => class extends B {}; class Local {} ${code}
            const report = []; try { const one = new X(); report.push(Object.keys(one).join(), one.z?.(), one instanceof X); } catch (e) { report.push(e.name); }
            report.push(X.y, X.name, Object.getPrototypeOf(X)?.name, Object.keys(X.prototype).join()); console.log(${at}, report.map(String).join(' '));`;
        });
        files['entry.js'] = all.map((_, at) => `import './${at}.js';`).join('\n');
        files['package.json'] = '{"type":"module"}';
        const fixture = await createFixture(files);
        cleanup = fixture.cleanup;
        const entry = join(fixture.dir, 'entry.js');
        const out = join(fixture.dir, 'out.cjs');
        // 번들은 이름이 같은 클래스를 구별하려고 이름을 바꾼다. 낮춘 클래스는 늘 원래 이름을 가진다.
        const names = target === '--target=es2021' ? ['--keep-names'] : [];
        const built = await runZntc([
          '--bundle',
          entry,
          '--format=iife',
          '-o',
          out,
          target,
          ...names,
        ]);
        expect(built.exitCode, built.stderr).toBe(0);
        expect((await runNode(out)).stdout).toBe((await runNode(entry)).stdout);
      });
});
