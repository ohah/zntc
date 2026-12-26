import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// `core.target` 은 출력에서 `target` 변수로 적힌다. 함수 안의 짧은 이름이 그 변수를 가리면 다른 값을 읽는다.
// 매개변수가 60개면 비워 두지 않은 한 글자 이름은 반드시 겹친다.
const names = Array.from({ length: 60 }, (_, i) => `p${i}`).join(', ');
const read = (value: string) => `const f = (${names}) => ${value}; console.log(f(1));`;
const files = {
  'package.json': '{ "type": "module" }',
  'dep.js': `export const target = 'target'; export let changing = 'a'; export const change = () => { changing = 'b'; }; export default 'default'; export function make() { return 'made'; }`,
  'named.js': `export { target, make as made } from './dep.js'; export { default } from './dep.js';`,
  'star.js': `export * from './dep.js'; export const more = 'more';`,
  'stars.js': `export * from './star.js'; export * from './other.js';`,
  'other.js': `export const other = 'other'; export * from './circle.js';`,
  'circle.js': `export * from './other.js'; export const inCircle = 'circle';`,
  'inner.js': `export * as inner from './star.js'; export * from './other.js';`,
  'passed.js': `import * as inner from './star.js'; export { inner }; export { inner as renamed };`,
  'deep.js': `export * as outer from './inner.js';`,
};
const imports: Record<string, [string, string[]]> = {
  star: ["import * as core from './star.js';", ['core.target', 'core.more', 'core.make()']],
  'two stars': [
    "import * as core from './stars.js';",
    ['core.target', 'core.other', 'core.inCircle'],
  ],
  named: ["import * as core from './named.js';", ['core.target', 'core.made()', 'core.default']],
  'member of a member': [
    "import * as core from './inner.js';",
    ['core.inner.target', 'core.other'],
  ],
  'two members deep': ["import * as core from './deep.js';", ['core.outer.inner.target']],
  'exported namespace': ["import { inner } from './inner.js';", ['inner.target', 'inner.make()']],
  'passed on namespace': [
    "import { inner, renamed } from './passed.js';",
    ['inner.target', 'renamed.more'],
  ],
  'default and names': [
    "import d, { target as t, made } from './named.js'; import e, { changing } from './dep.js';",
    ['t', 'd', 'e', 'made()', 'changing'],
  ],
};
// 이름공간을 값으로도 쓰면 어떤 멤버를 읽는지 알 수 없다.
const uses: Record<string, (local: string) => string> = {
  'members only': () => '',
  'as a value': (local) => `globalThis.kept = ${local};`,
  'by a computed name': (local) => `globalThis.kept = (key) => ${local}[key];`,
  exported: (local) => `export { ${local} as again };`,
};

describe('names that stand for members of a namespace', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  for (const args of [
    ['--target=es2022'],
    ['--target=es5'],
    ['--splitting'],
    ['--platform=react-native'],
  ]) {
    test(`are not hidden by short names in functions, ${args.join(' ')}`, async () => {
      const entries: Record<string, string> = {};
      for (const [name, [statement, values]] of Object.entries(imports)) {
        const local = statement
          .match(/\* as (\w+)|\{ (?:default as )?(\w+)/)!
          .slice(1)
          .find(Boolean)!;
        for (const [use, code] of Object.entries(uses)) {
          if (name === 'default and names' && use !== 'members only') continue;
          entries[`${name}-${use}.js`.replaceAll(' ', '-')] =
            `${statement} ${code(local)} ${values.map((value) => `{ ${read(value)} }`).join(' ')}`;
        }
      }
      const fixture = await createFixture({ ...files, ...entries });
      cleanup = fixture.cleanup;
      for (const entry of Object.keys(entries)) {
        const file = join(fixture.dir, entry);
        const output =
          args[0] === '--splitting'
            ? ['--outdir', join(fixture.dir, 'out'), '--format=esm']
            : ['-o', join(fixture.dir, 'out', entry), '--format=iife'];
        const built = await runZntc(['--bundle', file, '--minify', ...args, ...output]);
        expect(built.exitCode, built.stderr).toBe(0);
        expect((await runNode(join(fixture.dir, 'out', entry))).stdout, entry).toBe(
          (await runNode(file)).stdout,
        );
      }
    }, 120_000);
  }
});
