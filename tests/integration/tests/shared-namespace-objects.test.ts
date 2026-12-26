import { afterEach, describe, expect, test } from 'bun:test';
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { OUTPUT_LAYOUTS, buildAndRunEntries, createFixture, runNode, runZntc } from './helpers';

// 이름공간을 값으로 쓰는 청크마다 객체를 따로 만들었다. 그 안의 이름은 소비자 청크에서 찾았으므로 `z.iso.date()` 가
// `z.date()` 를 부르거나 없는 이름을 읽었고, 두 청크가 본 같은 이름공간은 서로 다른 객체였다.
const files = {
  'package.json': '{"type":"module"}',
  'iso.js': "export const date = () => 'iso.date'; export const time = () => 'iso.time';",
  'all.js': "export * as iso from './iso.js'; export const date = () => 'all.date';",
  'index.js': "export * as z from './all.js';",
  'lazy.js':
    "import { z } from './index.js'; export const run = (first) => { console.log(first, z.date(), z.iso.date()); console.log(z.iso.time()); };",
  'one.js':
    "import { z } from './index.js'; export const inner = () => z.iso; export const whole = () => Object(z);",
  'two.js':
    "import * as iso from './iso.js'; import * as all from './all.js'; export const inner = () => Object(iso); export const whole = () => Object(all);",
  // `require()` 로 읽는 파일은 함수로 감싸고, 그 안에서 이름공간 변수를 한 번 더 선언했다.
  'wrapped.js':
    "import * as iso from './iso.js'; import { z } from './index.js'; export const inner = () => Object(iso); export const whole = () => Object(z);",
  'read.cjs': "module.exports = require('./wrapped.js');",
  'left.js': "export * as right from './right.js'; export const side = 'l';",
  'right.js': "export * as left from './left.js'; export const side = 'r';",
};
const mains: Record<string, string> = {
  'members of a namespace inside of a namespace':
    "import { z } from './index.js'; import('./lazy.js').then((m) => m.run(z.date()));",
  'the same object in two chunks':
    "Promise.all([import('./one.js'), import('./two.js')]).then(([a, b]) => console.log(a.inner() === b.inner(), a.whole() === b.whole(), Object.keys(a.whole()).sort().join()));",
  'the same object in two files':
    "import * as a from './one.js'; import * as b from './two.js'; console.log(a.inner() === b.inner(), a.whole() === b.whole(), a.whole().iso === b.inner(), a.inner().date());",
  'one member and the object':
    "import * as all from './all.js'; import { inner } from './two.js'; console.log(all.iso.time(), all.iso === inner());",
  'modules that import() opens as well':
    "import * as iso from './iso.js'; import { z } from './index.js'; const names = (v) => Object.keys(v).filter((k) => !/^(default|module.exports|__esModule)$/.test(k)).sort().join(); const here = [Object(iso), Object(z)].map(names); Promise.all([import('./iso.js'), import('./all.js')]).then((all) => console.log(here.join('|'), all.map(names).join('|'), z.iso.time(), Object(z).iso.date()));",
  // iso.js 의 청크는 `import()` 로도 열려서 객체를 내보낼 수 없다. 읽는 청크마다 객체가 있지만 이름과 값은 같다.
  'the same names and values where every chunk has its own object':
    "const text = (v) => Object.keys(v).filter((k) => !/^(default|module.exports|__esModule)$/.test(k)).sort().map((k) => k + '=' + v[k]()).join(); Promise.all([import('./one.js'), import('./two.js'), import('./iso.js')]).then(([a, b, iso]) => console.log([a.inner(), b.inner(), a.whole().iso, b.whole().iso, iso].map(text).join('|')));",
  'a file that require() reads':
    "Promise.all([import('./read.cjs'), import('./two.js')]).then(([{ default: a }, b]) => console.log(a.inner().date(), Object.keys(a.whole()).sort().join(), a.inner() === b.inner(), a.whole() === b.whole()));",
  'a file that require() reads next to import *':
    "import a from './read.cjs'; import * as iso from './iso.js'; import('./two.js').then((b) => console.log(a.inner() === iso, b.inner() === iso, a.whole().iso === iso, Object(iso).time()));",
  'a wrapped file behind files that pass it on':
    "import { z } from './index.js'; import a from './read.cjs'; globalThis.later = () => require('./all.js'); console.log(Object(z).iso.time(), z.date(), z.iso.date(), a.whole() === z, Object.keys(Object(z)).sort().join());",
  'two files that export each other':
    "import * as left from './left.js'; const all = Object(left); console.log(all.right.left === all, all.right.left.right.side, all.side);",
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('one object for a namespace', () => {
  for (const [name, code] of Object.entries(mains)) {
    test(
      name,
      async () => {
        const fixture = await createFixture({ ...files, 'main.js': code });
        cleanup = fixture.cleanup;
        const expected = (await runNode(join(fixture.dir, 'main.js'))).stdout;
        for (const [layout, format] of OUTPUT_LAYOUTS) {
          // 보존된 CommonJS 파일과 한 파일 안에서 `import()` 로 여는 모듈은 객체를 따로 만든다. 값은 같아야 한다.
          const separate =
            (layout === 'preserve-modules' && format === 'cjs') ||
            (layout === 'single' && code.includes('import('));
          const values = (text: string) =>
            separate ? text.replace(/\b(true|false)\b/g, '') : text;
          for (const args of [[], ['--minify'], ['--target=es5']]) {
            const actual = await buildAndRunEntries(
              fixture.dir,
              ['main.js'],
              [layout, format],
              args,
            );
            expect(actual.map(values), [layout, format, ...args].join(' ')).toEqual([
              values(expected),
            ]);
          }
        }
      },
      60_000,
    );
  }

  test('many chunks do not repeat it', async () => {
    const readers = Array.from({ length: 5 }, (_, i) => `reader${i}.js`);
    const fixture = await createFixture({
      ...files,
      ...Object.fromEntries(
        readers.map((file) => [
          file,
          "import { z } from './index.js'; export const read = () => Object(z.iso).date();",
        ]),
      ),
      'main.js': readers
        .map((file) => `import('./${file}').then((m) => console.log(m.read()));`)
        .join('\n'),
    });
    cleanup = fixture.cleanup;
    const out = join(fixture.dir, 'out');
    const built = await runZntc([
      '--bundle',
      join(fixture.dir, 'main.js'),
      '--splitting',
      '--format=esm',
      '--outdir',
      out,
    ]);
    expect(built.exitCode, built.stderr).toBe(0);
    const text = readdirSync(out)
      .map((file) => readFileSync(join(out, file), 'utf8'))
      .join('\n');
    expect(text.split('get time()').length - 1).toBe(1);
  });
});
