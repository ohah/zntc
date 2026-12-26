import { afterEach, describe, expect, test } from 'bun:test';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { OUTPUT_LAYOUTS, buildAndRunEntries, createFixture, runNode, runZntc } from './helpers';

// 다른 모듈의 이름공간을 내보내는 모듈에는 그 객체를 담는 변수가 없다. 한 파일을 더 거쳐 내보내면 원래 파일의
// 지역 이름을, 나뉜 출력에서는 선언하지 않은 이름을 내보냈고, `import()` 로 여는 모듈은 있지도 않은
// `exports_a` 를 찾다가 빌드가 `MissingWrapperSymbol` 로 끝났다.
const library = {
  'a.js': 'export let n = 1; export const up = () => { n++; }; export const k = { x: 5 };',
  'as.js': "export * as A from './a.js';",
  'import.js': "import * as A from './a.js'; export { A };",
  // 큰 패키지의 모양: 이름공간, 그 안의 이름, default 를 모두 내보낸다.
  'both.js': "import * as A from './a.js'; export * from './a.js'; export { A }; export default A;",
  'second.js': "export { A } from './import.js'; export { A as B } from './as.js';",
  'star.js': "export * from './second.js'; export const own = 1;",
  'inner.js':
    "export * as deep from './as.js'; export { A as C } from './import.js'; export const own = 2;",
  'used.js': "import { A } from './import.js'; export { A }; export const read = () => A.k.x;",
  // 이름공간 안의 이름공간. 두 파일이 서로를 담아도 된다.
  'nested.js':
    "import * as outer from './import.js'; import * as A from './a.js'; export { outer, A }; export const same = () => outer.A === A;",
  'ring1.js': "export * as two from './ring2.js'; export * as A from './a.js';",
  'ring2.js': "export * as one from './ring1.js'; export const own = 3;",
};
const show =
  'const s = (v, d = 0) => d > 4 ? "..." : v && typeof v === "object" ? "{" + Object.keys(v).filter((k) => k !== "__esModule" && k !== "module.exports" && k !== "default").sort().map((k) => k + ":" + s(v[k], d + 1)).join() + "}" : typeof v === "function" ? "f" : String(v);';
const files = ['as', 'import', 'both', 'second', 'star', 'inner', 'used', 'nested', 'ring1'];

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('a module that exports the namespace of another one', () => {
  for (const name of files) {
    const path = `./${name}.js`;
    const member = name === 'inner' ? 'C' : 'A';
    const consumers: Record<string, string> = {
      members: `import { ${member} } from '${path}'; ${member}.up(); console.log(${member}.n, ${member}.k.x);`,
      value: `import { ${member} as v } from '${path}'; import * as all from '${path}'; console.log(s(v), s(all), v === all.${member});`,
      'import()': `import('${path}').then((m) => { console.log(s(m), m.${member} === m.${member}); m.${member}.up(); console.log(m.${member}.n); });`,
      'both ways': `import { ${member} } from '${path}'; console.log(${member}.n); globalThis.later = () => import('${path}'); later().then((m) => console.log(s(m), m.${member} === ${member}));`,
    };
    test(`${name}.js inside of a bundle`, async () => {
      const mains = Object.fromEntries(
        Object.values(consumers).map((code, i) => [`main${i}.js`, `${show} ${code}`]),
      );
      const fixture = await createFixture({
        ...library,
        'package.json': '{"type":"module"}',
        ...mains,
      });
      cleanup = fixture.cleanup;
      for (const [i, use] of Object.keys(consumers).entries()) {
        const expected = (await runNode(join(fixture.dir, `main${i}.js`))).stdout;
        for (const [layout, format] of OUTPUT_LAYOUTS) {
          // ES 모듈이 아닌 나눈 출력에서 서로를 부르는 두 청크는 먼저 불린 쪽이 상대의 빈 `exports` 를 읽는다.
          // 이름공간과 무관하고, 부르는 순서에 따라 다르다.
          if (name === 'ring1' && layout === 'splitting' && format !== 'esm') continue;
          for (const args of [[], ['--minify'], ['--target=es5']]) {
            expect(
              await buildAndRunEntries(fixture.dir, [`main${i}.js`], [layout, format], args),
              [use, layout, format, ...args].join(' '),
            ).toEqual([expected]);
          }
        }
      }
    }, 240_000);

    test(`${name}.js as a library`, async () => {
      const fixture = await createFixture({ ...library, 'package.json': '{"type":"module"}' });
      cleanup = fixture.cleanup;
      const read = `${show} console.log(s(m), m.${member} === m.${member}); m.${member}.up(); console.log(m.${member}.n);`;
      writeFileSync(join(fixture.dir, 'user.js'), `import * as m from '${path}'; ${read}`);
      const expected = (await runNode(join(fixture.dir, 'user.js'))).stdout;
      for (const format of ['esm', 'cjs']) {
        for (const layout of [['-o', `out/${name}.js`], ['--splitting'], ['--preserve-modules']]) {
          for (const args of [[], ['--minify'], ['--target=es5']]) {
            const out = join(fixture.dir, 'out');
            const built = await runZntc([
              '--bundle',
              join(fixture.dir, path),
              `--format=${format}`,
              '--platform=node',
              ...(layout[0] === '-o'
                ? ['-o', join(fixture.dir, layout[1]!)]
                : [...layout, '--outdir', out]),
              ...args,
            ]);
            expect(built.exitCode, built.stderr).toBe(0);
            writeFileSync(
              join(out, 'package.json'),
              JSON.stringify({ type: format === 'esm' ? 'module' : 'commonjs' }),
            );
            writeFileSync(join(out, 'user.mjs'), `import * as m from '${path}'; ${read}`);
            expect(
              (await runNode(join(out, 'user.mjs'))).stdout,
              [format, ...layout, ...args].join(' '),
            ).toBe(expected);
          }
        }
      }
    }, 240_000);
  }
});
