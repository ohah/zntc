import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { OUTPUT_LAYOUTS, buildAndRunEntries, createFixture, runNode, runZntc } from './helpers';

// `export * from './plain.cjs'` 의 이름은 실행해야 알 수 있고, `default` 는 거기 들어가지 않는다. 그런 파일의
// 이름공간은 빌드 때 아는 이름만 담거나 `default` 를 더 가지고 있었다.
const files = {
  'package.json': '{"type":"module"}',
  'plain.cjs': 'exports.p = 1; exports.add = (n) => { exports.p += n; };',
  'code.cjs':
    "Object.defineProperty(exports, '__esModule', { value: true }); exports.a = 'a'; exports.default = 'nobody passes this on';",
  'pure.js': "export * from './plain.cjs';",
  'two.js': "export * from './plain.cjs'; export * from './code.cjs';",
  'mix.js': "export * from './code.cjs'; export const own = 'own', a = 'hidden';",
  'deep.js': "export * from './mix.js'; export * from './plain.cjs'; export const more = 'more';",
  'own-default.js': "export * from './code.cjs'; export default 'mine';",
};
const show =
  "const s = (v) => Object.keys(v).filter((k) => k !== '__esModule' && k !== 'module.exports').sort().map((k) => k + '=' + (typeof v[k] === 'function' ? 'f' : v[k])).join();";
const uses = {
  'a value': (path: string) =>
    `import * as ns from '${path}'; const o = Object(ns); console.log(s(o), 'default' in o);`,
  members: (path: string) =>
    `import * as ns from '${path}'; console.log(ns.a, ns.p, ns.own, typeof ns.default);`,
  'export * as': (path: string) =>
    `export * as ns from '${path}'; import { ns } from './main.js'; globalThis.later = () => console.log(s(Object(ns)), ns.a, ns.p); later();`,
  'members of export * as': (path: string) =>
    `export * as ns from '${path}'; import { ns } from './main.js'; globalThis.later = () => console.log(ns.a, ns.p, ns.own); later();`,
  'import()': (path: string) => `import('${path}').then((o) => console.log(s(o), 'default' in o));`,
  'both ways': (path: string) =>
    `import * as ns from '${path}'; import('${path}').then((o) => console.log(s(o), s(Object(ns)), ns.p === o.p));`,
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('names of CommonJS files behind export *', () => {
  for (const file of ['pure', 'two', 'mix', 'deep', 'own-default']) {
    test(`${file}.js`, async () => {
      for (const [use, code] of Object.entries(uses)) {
        const fixture = await createFixture({
          ...files,
          'main.js': `${show} ${code(`./${file}.js`)}`,
        });
        cleanup = fixture.cleanup;
        const main = join(fixture.dir, 'main.js');
        const expected = (await runNode(main)).stdout;
        for (const [layout, format] of OUTPUT_LAYOUTS) {
          // 보존된 ES 모듈 파일은 실행해야 아는 이름을 내보낼 수 없다.
          if (
            layout === 'preserve-modules' &&
            format === 'esm' &&
            use !== 'a value' &&
            use !== 'members'
          )
            continue;
          for (const args of [[], ['--minify'], ['--target=es5']]) {
            const got = await buildAndRunEntries(fixture.dir, ['main.js'], [layout, format], args);
            expect(got, [use, layout, format, ...args].join(' ')).toEqual([expected]);
          }
        }
        for (const args of [[], ['--minify']]) {
          const out = join(fixture.dir, 'native.cjs');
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
          expect((await runNode(out)).stdout, [use, 'react-native', ...args].join(' ')).toBe(
            expected,
          );
        }
        await cleanup();
      }
    }, 120_000);
  }

  // 스크립트로 쓰는 라이브러리는 이름을 객체로 돌려준다.
  test.each(['pure', 'two', 'mix', 'deep', 'own-default'])('%s.js as a library', async (file) => {
    const fixture = await createFixture({
      ...files,
      'main.js': `${show} import * as lib from './${file}.js'; console.log(s(lib));`,
      'use.cjs': `${show} console.log(s(require('./out.cjs')));`,
    });
    cleanup = fixture.cleanup;
    const expected = (await runNode(join(fixture.dir, 'main.js'))).stdout;
    const out = join(fixture.dir, 'out.cjs');
    for (const format of ['cjs', 'umd', 'iife']) {
      for (const args of [[], ['--minify'], ['--target=es5']]) {
        const built = await runZntc([
          '--bundle',
          join(fixture.dir, `${file}.js`),
          `--format=${format}`,
          '--global-name=Lib',
          '-o',
          out,
          ...args,
        ]);
        expect(built.exitCode, built.stderr).toBe(0);
        if (format === 'iife')
          await Bun.write(out, `${await Bun.file(out).text()}\nmodule.exports = Lib;`);
        expect(
          (await runNode(join(fixture.dir, 'use.cjs'))).stdout,
          [format, ...args].join(' '),
        ).toBe(expected);
      }
    }
  });

  // 이름공간 안에 CommonJS 이름공간이 있고 복사할 이름은 없는 파일.
  test('a file whose only export is the namespace of a CommonJS file', async () => {
    const fixture = await createFixture({
      ...files,
      'inner.js': "export * as inner from './plain.cjs';",
      'beside.js': "export * as inner from './plain.cjs'; export const own = 'own';",
      'both.js': "export * as inner from './plain.cjs'; export * from './code.cjs';",
      ...Object.fromEntries(
        ['inner', 'beside', 'both'].map((file) => [
          `${file}-main.js`,
          `${show} import * as all from './${file}.js'; const o = Object(all); console.log('a' in o, 'default' in o, s(o.inner), o.inner.p, o.own, o.a);`,
        ]),
      ),
    });
    cleanup = fixture.cleanup;
    for (const file of ['inner', 'beside', 'both']) {
      const main = join(fixture.dir, `${file}-main.js`);
      const out = join(fixture.dir, 'out.cjs');
      const expected = (await runNode(main)).stdout;
      for (const format of ['cjs', 'iife']) {
        for (const args of [[], ['--minify'], ['--target=es5']]) {
          const built = await runZntc(['--bundle', main, `--format=${format}`, '-o', out, ...args]);
          expect(built.exitCode, built.stderr).toBe(0);
          expect((await runNode(out)).stdout, [file, format, ...args].join(' ')).toBe(expected);
        }
      }
    }
  });
});
