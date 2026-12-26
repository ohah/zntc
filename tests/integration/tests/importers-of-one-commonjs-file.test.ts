import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// `.mjs` 는 Node 처럼 `module.exports` 를 default 로 받고, 그 밖의 파일은 `__esModule` 이 있으면 `exports.default` 를
// 받는다. 한 CommonJS 파일을 둘이 함께 쓰면 저마다 자기 답을 받아야 한다. 전에는 먼저 읽힌 파일의 답을 모두가 받았고,
// 무엇이 먼저 읽히는지는 스레드 수에 달려 있었다.
const read = (kind: string, code: string) =>
  `${code}; Promise.resolve(value).then((v) => console.log('${kind}', typeof v === 'object' ? 'module.exports' : v));`;
const forms: Record<string, (kind: string) => string> = {
  default: () => "import value from './shared.cjs'",
  namespace: () => "import * as ns from './shared.cjs'; const value = ns.default",
  'passed on': (kind) => `import { value } from './pass-${kind}.${kind}'`,
  'member of a file': (kind) =>
    `import * as file from './pass-${kind}.${kind}'; const value = file.value`,
  'member of an object': (kind) =>
    `import * as file from './pass-${kind}.${kind}'; globalThis.file = file; const { value } = globalThis.file`,
  'through a star': (kind) => `import { value } from './star-${kind}.${kind}'`,
  'import()': () => "const value = import('./shared.cjs').then((ns) => ns.default)",
  'import() beside another import': (kind) =>
    `import './other-${kind}.${kind}'; const value = import('./shared.cjs').then((ns) => ns.default)`,
};
const expected: Record<string, string> = { mjs: 'mjs module.exports', js: 'js inner' };
const files: Record<string, string> = {
  'shared.cjs':
    "Object.defineProperty(exports, '__esModule', { value: true }); exports.default = 'inner'; exports.name = 'name';",
};
for (const kind of ['mjs', 'js']) {
  files[`pass-${kind}.${kind}`] = "export { default as value } from './shared.cjs';";
  files[`star-${kind}.${kind}`] = `export * from './pass-${kind}.${kind}';`;
  // 반대쪽 종류의 정적 import 가 옆에 있어도 `import()` 의 답은 그대로다.
  files[`other-${kind}.${kind}`] = `import './reads-${kind === 'mjs' ? 'js.js' : 'mjs.mjs'}';`;
  files[`reads-${kind}.${kind}`] = "import value from './shared.cjs'; globalThis.read = value;";
}
const outputs = {
  'one file': ['--format=esm'],
  'one CommonJS file': ['--format=cjs'],
  chunks: ['--format=esm', '--splitting'],
  'CommonJS chunks': ['--format=cjs', '--splitting'],
  'preserved modules': ['--format=esm', '--preserve-modules'],
  'preserved CommonJS modules': ['--format=cjs', '--preserve-modules'],
};

describe('importers that read the default of one CommonJS file in their own way', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  for (const [name, args] of Object.entries(outputs)) {
    test(
      name,
      async () => {
        const many = args.length > 1;
        const entries: Record<string, string> = {};
        const wanted: Record<string, string> = {};
        for (const [index, [form, code]] of Object.entries(forms).entries()) {
          for (const kind of ['mjs', 'js']) {
            // 보존된 파일은 Node 의 `import()` 로 열리므로 언제나 Node 처럼 읽는다.
            const always = name.startsWith('preserved') && form.startsWith('import()');
            entries[`${kind}${index}.${kind}`] = read(kind, code(kind));
            wanted[`${kind}${index}`] = always ? `${kind} module.exports` : expected[kind];
          }
          for (const [first, second] of [
            ['mjs', 'js'],
            ['js', 'mjs'],
          ]) {
            if (many) continue;
            entries[`${first}First${index}.js`] =
              `import './${first}${index}.${first}'; import './${second}${index}.${second}';`;
          }
        }
        const fixture = await createFixture({ ...files, ...entries });
        cleanup = fixture.cleanup;
        const out = join(fixture.dir, 'out');
        for (const minify of [[], ['--minify']]) {
          if (many) {
            const all = Object.keys(entries).map((entry) => join(fixture.dir, entry));
            const built = await runZntc([
              '--bundle',
              ...all,
              '--outdir',
              out,
              '--platform=node',
              ...args,
              ...minify,
            ]);
            expect(built.exitCode, built.stderr).toBe(0);
            for (const [entry, value] of Object.entries(wanted))
              expect((await runNode(join(out, `${entry}.js`))).stdout, entry).toBe(value);
            continue;
          }
          for (const entry of Object.keys(entries).filter((entry) => entry.includes('First'))) {
            const file = join(out, entry);
            const input = join(fixture.dir, entry);
            const built = await runZntc([
              '--bundle',
              input,
              '-o',
              file,
              '--platform=node',
              ...args,
              ...minify,
            ]);
            expect(built.exitCode, built.stderr).toBe(0);
            const lines = (await runNode(file)).stdout.split('\n').sort();
            expect(lines, entry).toEqual([expected.js, expected.mjs]);
          }
        }
      },
      120_000,
    );
  }
});
