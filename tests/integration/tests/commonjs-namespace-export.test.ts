import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { OUTPUT_LAYOUTS, buildAndRunEntries, createFixture, runNode, runZntc } from './helpers';

// CommonJS 파일의 이름은 실행해야 알 수 있다. 그 이름공간을 내보내는 파일을 거치면 빌드 때 아는 이름으로 객체를
// 만들어서 늘 비어 있었고(`var code_ns = {}`), 나눈 출력에서는 선언하지 않은 이름을 내보냈다.
const files = {
  'package.json': '{"type":"module"}',
  'code.cjs': 'exports.c = 1; exports.f = () => 2;',
  'as.js': "export * as code from './code.cjs';",
  'import.js': "import * as code from './code.cjs'; export { code };",
  'two.js': "export { code } from './as.js'; export { code as other } from './import.js';",
  'star.js': "export * from './as.js'; export const own = 1;",
};
const show =
  "const s = (v) => Object.keys(v).filter((k) => k !== '__esModule' && k !== 'module.exports').sort().join();";

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('the namespace of a CommonJS file, exported by another file', () => {
  for (const barrel of ['as', 'import', 'two', 'star']) {
    const path = `./${barrel}.js`;
    const mains = {
      members: `import { code } from '${path}'; console.log(code.c, code.f(), code.default.c);`,
      value: `import { code } from '${path}'; console.log(s(code), s(code.default));`,
      'the namespace of the barrel': `import * as all from '${path}'; const o = Object(all); console.log(Object.keys(o).sort().join(), s(o.code), o.code.f());`,
      'import()': `import('${path}').then((m) => console.log(s(m.code), m.code.f(), m.code.default.c));`,
      'both ways': `import { code } from '${path}'; console.log(code.c); globalThis.later = () => import('${path}'); later().then((m) => console.log(m.code.c, m.code.f()));`,
    };
    test(`${barrel}.js in a bundle`, async () => {
      const entries = Object.values(mains).map((code, i) => [`main${i}.js`, `${show} ${code}`]);
      const fixture = await createFixture({ ...files, ...Object.fromEntries(entries) });
      cleanup = fixture.cleanup;
      for (const [i, use] of Object.keys(mains).entries()) {
        const expected = (await runNode(join(fixture.dir, `main${i}.js`))).stdout;
        for (const [layout, format] of OUTPUT_LAYOUTS) {
          for (const args of [[], ['--minify'], ['--target=es5']]) {
            expect(
              await buildAndRunEntries(fixture.dir, [`main${i}.js`], [layout, format], args),
              [use, layout, format, ...args].join(' '),
            ).toEqual([expected]);
          }
        }
      }
    }, 60_000);

    test(`${barrel}.js in a React Native release bundle`, async () => {
      const code = `import { code } from '${path}'; console.log(code.c, code.f(), Object.keys(code).sort().join());`;
      const fixture = await createFixture({ ...files, 'main.js': code });
      cleanup = fixture.cleanup;
      for (const args of [[], ['--minify']]) {
        const out = join(fixture.dir, 'out.cjs');
        const main = join(fixture.dir, 'main.js');
        const built = await runZntc([
          '--bundle',
          main,
          '--platform=react-native',
          '--format=iife',
          '-o',
          out,
          ...args,
        ]);
        expect(built.exitCode, built.stderr).toBe(0);
        expect((await runNode(out)).stdout, args.join()).toBe('1 2 c,default,f');
      }
    });
  }
});
