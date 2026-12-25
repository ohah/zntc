import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { OUTPUT_LAYOUTS, buildAndRunEntries, createFixture, runZntc } from './helpers';

// JSON 은 ES 모듈로 바뀐 뒤 스크립트와 같은 길을 가지만, 청크에 모듈을 나눠 담는 단계는 스크립트만
// 받았다. 그래서 JSON 을 가져오는 코드는 남고 값은 어느 파일에도 없었다 ("_default is not defined").
const DATA = JSON.stringify({ a: 1, 'b-c': 2, big: 'ZZZ', nested: { x: [1, 2] }, default: 9 });

const cases: Record<
  string,
  { files: Record<string, string>; entries?: string[]; expected: string[] }
> = {
  'default import': {
    files: {
      'main.js': "import d from './d.json'; console.log(d.a, d['b-c'], d.nested.x[1], d.default);",
    },
    expected: ['1 2 2 9'],
  },
  'named imports of top-level keys': {
    files: { 'main.js': "import { a, big } from './d.json'; console.log(a, big);" },
    expected: ['1 ZZZ'],
  },
  'namespace import': {
    files: {
      'main.js':
        "import * as n from './d.json'; const k = 'big'; console.log(n.a, n[k], n.default.a);",
    },
    expected: ['1 ZZZ 1'],
  },
  'arrays and scalars': {
    files: {
      'main.js':
        "import l from './l.json'; import s from './s.json'; import n from './n.json'; console.log(l.length, s, n);",
      'l.json': '[1,2,3]',
      's.json': '"str"',
      'n.json': 'null',
    },
    expected: ['3 str null'],
  },
  'shared by two entries': {
    entries: ['main.js', 'other.js'],
    files: {
      'main.js': "import d from './d.json'; console.log('main', d.a);",
      'other.js': "import d, { big } from './d.json'; console.log('other', d.a, big);",
    },
    expected: ['main 1', 'other 1 ZZZ'],
  },
  'different keys in two entries': {
    entries: ['main.js', 'other.js'],
    files: {
      'main.js': "import { a } from './d.json'; console.log(a);",
      'other.js': "import { big } from './d.json'; console.log(big);",
    },
    expected: ['1', 'ZZZ'],
  },
  'only in a dynamic chunk': {
    files: {
      'main.js': "import('./lazy.js').then((m) => console.log(m.v));",
      'lazy.js': "import d from './d.json'; export const v = d.a;",
    },
    expected: ['1'],
  },
  'shared with a dynamic chunk': {
    files: {
      'main.js':
        "import d, { big } from './d.json'; import('./lazy.js').then((m) => console.log(d.a, big, m.v, m.o === d));",
      'lazy.js': "import d, { a } from './d.json'; export const v = a; export const o = d;",
    },
    expected: ['1 ZZZ 1 true'],
  },
  'imported by import()': {
    files: {
      'main.js': "import('./d.json').then((m) => console.log(m.default.a, m.big));",
    },
    expected: ['1 ZZZ'],
  },
  // Node 는 스크립트를 `type: "json"` 으로 부르면 거절한다.
  'imported by import() with attributes': {
    files: {
      'main.js':
        "import('./d.json', { with: { type: 'json' } }).then((m) => console.log(m.default.a, m.big));",
    },
    expected: ['1 ZZZ'],
  },
  're-exported': {
    files: {
      'main.js':
        "import { pkg, a, big, all } from './lib.js'; console.log(pkg.a, a, big, all.nested.x[0]);",
      'lib.js':
        "export { default as pkg, a } from './d.json'; export * from './d.json'; export * as all from './d.json';",
    },
    expected: ['1 1 ZZZ 1'],
  },
  required: {
    files: {
      'main.js': "const d = require('./d.json'); console.log(d.a, d['b-c'], d.default);",
    },
    expected: ['1 2 9'],
  },
  'required and imported': {
    entries: ['main.js', 'other.js'],
    files: {
      'main.js':
        "import x, { a } from './d.json'; const d = require('./d.json'); console.log(x.a, a, d.big, x === d);",
      'other.js': "import d from './d.json'; console.log(d.big);",
    },
    expected: ['1 1 ZZZ true', 'ZZZ'],
  },
  'next to a script of the same name': {
    files: {
      'main.js':
        "import d from './d.json'; import { v } from './d.js'; import s from './sub/d.json'; console.log(d.a, v, s.a);",
      'd.js': "export const v = 'script';",
      'sub/d.json': '{"a":77}',
    },
    expected: ['1 script 77'],
  },
  'same key in two files': {
    files: {
      'main.js':
        "import { name } from './p.json'; import { name as other } from './q.json'; const _default = 5; console.log(name, other, _default);",
      'p.json': '{"name":"P"}',
      'q.json': '{"name":"Q"}',
    },
    expected: ['P Q 5'],
  },
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('JSON in every output layout', () => {
  for (const [name, { files, entries = ['main.js'], expected }] of Object.entries(cases)) {
    for (const [layout, format] of OUTPUT_LAYOUTS) {
      if (layout === 'single' && entries.length > 1) continue;
      test(`${name}: ${layout} ${format}`, async () => {
        const fixture = await createFixture({ 'd.json': DATA, ...files });
        cleanup = fixture.cleanup;
        for (const args of [[], ['--minify']]) {
          expect(
            await buildAndRunEntries(fixture.dir, entries, [layout, format], args),
            args.join(),
          ).toEqual(expected);
        }
      });
    }
  }
});

// 보존된 파일은 번들 안에서 안 쓰는 이름도 모두 내보낸다. `--minify` 는 그 선언을 지웠고, 순수한 모듈의
// 다시 내보내기는 원본 파일 없이 이름만 남아 둘 다 파일 전체가 SyntaxError 였다.
describe('preserve-modules keeps what its files export', () => {
  const files = {
    'package.json': '{"sideEffects":false}',
    'main.js': "import { a } from './lib.js'; console.log(a[0]);",
    'lib.js':
      "import { z } from './z.js'; export { h } from './h.js'; export * from './g.js'; export const a = [1]; export const b = [z]; export function f() { return z; } export default class {}",
    'z.js': 'export const z = [5];',
    'h.js': 'export const h = 1;',
    'g.js': 'export const g = 1;',
  };

  for (const args of [[], ['--minify']]) {
    test(`unused exports ${args.join()}`, async () => {
      const fixture = await createFixture(files);
      cleanup = fixture.cleanup;
      expect(
        await buildAndRunEntries(fixture.dir, ['main.js'], ['preserve-modules', 'esm'], args),
      ).toEqual(['1']);
    });

    test(`a deep import finds an export the entry does not use ${args.join()}`, async () => {
      const fixture = await createFixture(files);
      cleanup = fixture.cleanup;
      const out = join(fixture.dir, 'out');
      const built = await runZntc([
        '--bundle',
        join(fixture.dir, 'main.js'),
        '--preserve-modules',
        '--format=cjs',
        '--outdir',
        out,
        ...args,
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      const lib = require(join(out, 'lib.js'));
      expect([lib.b[0][0], lib.f()[0], typeof lib.default]).toEqual([5, 5, 'function']);
    });
  }
});
