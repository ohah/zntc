import { afterEach, describe, expect, test } from 'bun:test';
import { readFileSync, readdirSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { OUTPUT_LAYOUTS, buildAndRunEntries, createFixture, runNode } from './helpers';

// `export default name` 문장은 부수효과가 있는 것으로 쳐서 늘 남았고, `name` 이 읽는 것도 모두 남았다. default 로
// 전체를 묶어 내보내는 패키지는 함수 하나만 가져와도 전부 출력에 들어갔다.
const library = {
  'package.json': '{"type":"module"}',
  'core.js': "export const make = () => 1; export const extra = 'UNREAD-EXTRA';",
  'space.js': "import * as z from './core.js'; export * from './core.js'; export default z;",
  'local.js': "const table = ['UNREAD-DEFAULT']; export const own = 1; export default table;",
  'imported.js':
    "import { extra } from './core.js'; export { make } from './core.js'; export default extra;",
  'function.js':
    "function big() { return 'UNREAD-FUNCTION'; } export default big; export const own = 1;",
  'changed.js':
    'let count = 1; export default count; export const up = () => ++count; export const own = 1;',
  'behind.js': "export { own } from './local.js'; export { default as table } from './local.js';",
  'undeclared.js': 'export default missing; export const own = 1;',
};
const unread: Record<string, string> = {
  'a namespace': "import { make } from './space.js'; console.log(make());",
  'a constant': "import { own } from './local.js'; console.log(own);",
  'an import': "import { make } from './imported.js'; console.log(make());",
  'a function': "import { own } from './function.js'; console.log(own);",
  'behind another file': "import { own } from './behind.js'; console.log(own);",
};
const read: Record<string, string> = {
  'a namespace': "import z from './space.js'; console.log(z.extra, z.make());",
  'a constant': "import table, { own } from './local.js'; console.log(table.join(), own);",
  'an import': "import extra from './imported.js'; console.log(extra);",
  'a function': "import big from './function.js'; console.log(big());",
  'a value that changes':
    "import first, { up } from './changed.js'; up(); console.log(first, up());",
  'behind another file': "import { table } from './behind.js'; console.log(table.join());",
  'import *':
    "import * as all from './local.js'; console.log(Object.keys(all).join(), all.default.join());",
  'import()':
    "import('./space.js').then((all) => console.log(all.default.extra, all.default.make()));",
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('export default name', () => {
  for (const [name, code] of Object.entries(unread)) {
    test(`${name}: is not in the output when nobody reads it`, async () => {
      const fixture = await createFixture({ ...library, 'main.js': code });
      cleanup = fixture.cleanup;
      const expected = (await runNode(join(fixture.dir, 'main.js'))).stdout;
      for (const layout of OUTPUT_LAYOUTS) {
        // 보존된 파일은 자기 이름을 모두 내보낸다.
        if (layout[0] === 'preserve-modules') continue;
        for (const args of [[], ['--minify']]) {
          const label = [...layout, ...args].join(' ');
          const actual = await buildAndRunEntries(fixture.dir, ['main.js'], layout, args);
          expect(actual, label).toEqual([expected]);
          const out = join(
            fixture.dir,
            readdirSync(fixture.dir).find((f) => f.startsWith('out-'))!,
          );
          const text = readdirSync(out).map((file) => readFileSync(join(out, file), 'utf8'));
          expect(text.join('').match(/UNREAD-\w+/g) ?? [], label).toEqual([]);
          rmSync(out, { recursive: true });
        }
      }
    }, 60_000);
  }

  for (const [n, [name, code]] of Object.entries(read).entries()) {
    test(`${name}: has its value`, async () => {
      const fixture = await createFixture({ ...library, 'main.js': code });
      cleanup = fixture.cleanup;
      const expected = (await runNode(join(fixture.dir, 'main.js'))).stdout;
      for (const [i, layout] of OUTPUT_LAYOUTS.entries()) {
        const args = [[], ['--minify'], ['--target=es5']][(n + i) % 3];
        expect(
          await buildAndRunEntries(fixture.dir, ['main.js'], layout, args),
          [...layout, ...args].join(' '),
        ).toEqual([expected]);
      }
    }, 30_000);
  }

  test('still throws when the name is not declared', async () => {
    const fixture = await createFixture({
      ...library,
      'main.js': "import { own } from './undeclared.js'; console.log(own);",
    });
    cleanup = fixture.cleanup;
    for (const layout of OUTPUT_LAYOUTS) {
      await expect(
        buildAndRunEntries(fixture.dir, ['main.js'], layout),
        layout.join(' '),
      ).rejects.toThrow('missing is not defined');
    }
  }, 30_000);
});
