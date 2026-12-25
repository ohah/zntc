import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { OUTPUT_LAYOUTS, buildAndRunEntries, createFixture, runNode, runZntc } from './helpers';

// `import`/`export` 가 없는 파일은 스크립트로 취급했다. 최상위 `await` 는 모듈에만 있는 문법인데
// 그 판정에 들어가지 않아, ESM 이 아닌 출력에서 낮추지 않은 `await` 가 함수 밖에 남았다.
const cases: Record<string, { files: Record<string, string>; expected: string }> = {
  'an entry with nothing but await': {
    files: { 'main.js': 'const x = await Promise.resolve(3); console.log(x);' },
    expected: '3',
  },
  'an entry that awaits import()': {
    files: {
      'main.js': "const m = await import('./a.js'); console.log(m.v);",
      'a.js': 'export const v = await Promise.resolve(5);',
    },
    expected: '5',
  },
  'an imported file with nothing but await': {
    files: {
      'main.js':
        "import './setup.js'; console.log(globalThis.ready); import('./lazy.js').then((m) => console.log(m.z));",
      'setup.js': 'globalThis.ready = await Promise.resolve(8);',
      'lazy.js': 'export const z = 9;',
    },
    expected: '8\n9',
  },
  'a dynamic chunk with nothing but await': {
    files: {
      'main.js': "import('./setup.js').then(() => console.log(globalThis.ready));",
      'setup.js': 'globalThis.ready = await Promise.resolve(8);',
    },
    expected: '8',
  },
  'for await': {
    files: {
      'main.js':
        "async function* g() { yield 1; yield 2; } for await (const x of g()) console.log(x); import('./lazy.js').then((m) => console.log(m.z));",
      'lazy.js': 'export const z = 9;',
    },
    expected: '1\n2\n9',
  },
  'next to require()': {
    files: {
      'main.js': "const r = require('./c.cjs'); console.log(r.x, await Promise.resolve(1));",
      'c.cjs': 'exports.x = 7;',
    },
    expected: '7 1',
  },
  'the this of a module': {
    files: { 'main.js': 'console.log(this, await 1);' },
    expected: 'undefined 1',
  },
  'await as the name of a variable in a script': {
    files: { 'main.js': 'var await = (x) => x + 1; console.log(await(3));' },
    expected: '4',
  },
  'await as the name of a parameter in a script': {
    files: {
      'main.js':
        "function f(await) { return await + 1; } console.log(f(3)); import('./lazy.js').then((m) => console.log(m.z));",
      'lazy.js': 'export const z = 9;',
    },
    expected: '4\n9',
  },
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('a file whose only module syntax is top-level await', () => {
  for (const [name, { files, expected }] of Object.entries(cases)) {
    for (const [layout, format] of OUTPUT_LAYOUTS) {
      test(`${name}: ${layout} ${format}`, async () => {
        const fixture = await createFixture(files);
        cleanup = fixture.cleanup;
        for (const args of [[], ['--minify']]) {
          expect(
            await buildAndRunEntries(fixture.dir, ['main.js'], [layout, format], args),
            args.join(),
          ).toEqual([expected]);
        }
      });
    }
  }

  test('names the module when the output cannot wait for it', async () => {
    const fixture = await createFixture({ 'main.js': 'await using r = open(); use(r);' });
    cleanup = fixture.cleanup;
    const built = await runZntc([
      '--bundle',
      join(fixture.dir, 'main.js'),
      '--splitting',
      '--format=cjs',
      '--outdir',
      join(fixture.dir, 'out'),
    ]);
    expect(built.exitCode).toBe(1);
    expect(built.stderr).toContain('main.js:1:7');
  });
});

// 파일 하나만 변환할 때는 스크립트로 남겨 두고 전체를 async 함수로 감싼다. 모듈로 보면 낮은 타겟에서
// ZNTC0001 오류가 된다.
describe('such a file transpiled alone is wrapped in an async function', () => {
  const files: Record<string, { source: string; expected: string }> = {
    'input.js': {
      source:
        'var n = 0; function get(v) { n++; return v; } console.log(get(null) ?? (await Promise.resolve(9)), n);',
      expected: '9 1',
    },
    'input.ts': {
      source:
        'function dec(target: any, context?: any) { return target; } @dec class C { x = 1; } const v: number = await Promise.resolve(new C().x); console.log(v);',
      expected: '1',
    },
    'input.jsx': {
      source:
        'const React = { createElement: (tag, props) => tag + props.a }; console.log(await Promise.resolve(<div a={1} />));',
      expected: 'div1',
    },
  };
  for (const [name, { source, expected }] of Object.entries(files)) {
    for (const target of ['es2017', 'es5']) {
      for (const format of ['esm', 'cjs', 'iife']) {
        test(`${name}: ${target} ${format}`, async () => {
          const fixture = await createFixture({ [name]: source });
          cleanup = fixture.cleanup;
          const output = join(fixture.dir, 'out.cjs');
          const built = await runZntc([
            join(fixture.dir, name),
            `--target=${target}`,
            `--format=${format}`,
            '-o',
            output,
          ]);
          expect(built.exitCode, built.stderr).toBe(0);
          expect((await runNode(output)).stdout).toBe(expected);
        });
      }
    }
  }
});
