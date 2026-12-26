import { afterEach, describe, expect, test } from 'bun:test';
import { readFileSync, readdirSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { OUTPUT_LAYOUTS, buildAndRunEntries, createFixture, runNode } from './helpers';

// 이름공간을 내보내는 파일이 그래프에 있다는 이유만으로 그 이름공간의 이름을 모두 남기면 안 된다.
// 큰 패키지는 `import * as z; export { z, z as default }` 와 `export * as locales` 를 같이 쓰기 때문에,
// 함수 하나만 가져와도 패키지 전체가 출력에 들어갔다.
const library = {
  'package.json': '{"type":"module"}',
  'loc.js': "export const big = 'UNREAD-LOCALE';",
  'util.js': "export const wrap = (x) => [x]; export const spare = () => 'UNREAD-SPARE';",
  'core.js':
    "export const make = () => 1; export const extra = 'UNREAD-EXTRA'; export * as util from './util.js'; export * as locales from './loc.js';",
  'import.js': "import * as z from './core.js'; export { z, z as default };",
  'as.js': "export * as z from './core.js';",
  'reader.js': `import * as core from './core.js'; import { util } from './core.js';
export const live = () => [util.wrap(1), core.make()];
export const dropped = (name) => [core.locales[name], util.spare(), core.extra];`,
  'again.js': "export { z, default } from './import.js'; export { z as y } from './as.js';",
  'star.js':
    "import * as z from './core.js'; export * from './core.js'; export { z, z as default };",
};
const consumers: Record<string, string> = {
  'a function next to namespaces': "import { make } from './star.js'; console.log(make());",
  'a namespace in a namespace':
    "import * as core from './core.js'; console.log(core.util.wrap(core.make()));",
  'import * and export {}': "import { z } from './import.js'; console.log(z.make());",
  'the same as default': "import z from './import.js'; console.log(z.make());",
  'one file further on': "import { z } from './again.js'; console.log(z.make());",
  'export * as, one file further on': "import { y } from './again.js'; console.log(y.make());",
  'a function in the same file reads more, and is dropped':
    "import { live } from './reader.js'; console.log(live());",
  'a member behind export *':
    "import { z } from './star.js'; console.log(z.make(), z.util.wrap(2));",
};
// 보존된 파일은 자기 이름을 모두 내보낸다.
const shaken = OUTPUT_LAYOUTS.filter(([layout]) => layout !== 'preserve-modules');

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

/** Everything that the builds in `dir` wrote since the last call. */
function takeOutput(dir: string): string {
  let text = '';
  for (const folder of readdirSync(dir).filter((name) => name.startsWith('out-'))) {
    for (const file of readdirSync(join(dir, folder))) {
      if (file.endsWith('.js')) text += readFileSync(join(dir, folder, file), 'utf8');
    }
    rmSync(join(dir, folder), { recursive: true });
  }
  return text;
}

describe('names of a namespace that nobody reads', () => {
  for (const [name, code] of Object.entries(consumers)) {
    test(`${name}: are not in the output`, async () => {
      const fixture = await createFixture({ ...library, 'main.js': code });
      cleanup = fixture.cleanup;
      const expected = (await runNode(join(fixture.dir, 'main.js'))).stdout;
      for (const layout of shaken) {
        for (const args of [[], ['--minify']]) {
          const label = [...layout, ...args].join(' ');
          const actual = await buildAndRunEntries(fixture.dir, ['main.js'], layout, args);
          expect(actual, label).toEqual([expected]);
          expect(takeOutput(fixture.dir).match(/UNREAD-\w+/g) ?? [], label).toEqual([]);
        }
      }
    }, 60_000);
  }

  test('are in the output when somebody can read them', async () => {
    const uses = {
      'whole.js':
        "import { z } from './import.js'; console.log(Object.keys(z).sort().join(), z.locales.big);",
      'computed.js':
        "import z from './again.js'; console.log(['extra', 'make'].map((k) => typeof z[k]).join());",
      'both.js':
        "import { z } from './star.js'; import * as core from './core.js'; console.log(z.make(), core.extra, z.util === core.util);",
      'dynamic.js':
        "import('./star.js').then((all) => console.log(all.default.extra, all.z.make()));",
    };
    const fixture = await createFixture({ ...library, ...uses });
    cleanup = fixture.cleanup;
    for (const [n, file] of Object.keys(uses).entries()) {
      const expected = (await runNode(join(fixture.dir, file))).stdout;
      for (const [i, layout] of OUTPUT_LAYOUTS.entries()) {
        const args = (n + i) % 2 ? ['--minify'] : [];
        expect(
          await buildAndRunEntries(fixture.dir, [file], layout, args),
          [file, ...layout, ...args].join(' '),
        ).toEqual([expected]);
      }
    }
  }, 60_000);

  test('leave no object behind', async () => {
    const code = consumers['a function next to namespaces']!;
    const fixture = await createFixture({ ...library, 'main.js': code });
    cleanup = fixture.cleanup;
    await buildAndRunEntries(fixture.dir, ['main.js'], ['single', 'esm']);
    expect(takeOutput(fixture.dir)).not.toContain('_ns');
  });
});
