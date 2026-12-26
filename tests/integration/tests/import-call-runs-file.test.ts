import { afterAll, afterEach, beforeAll, describe, expect, test } from 'bun:test';
import { readdirSync, readFileSync, realpathSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { build, close, init, watch, type WatchRebuildEvent } from '../../../packages/core/index';
import { OUTPUT_LAYOUTS, buildAndRunEntries, createFixture, runNode } from './helpers';

// 부작용이 없다고 적은 패키지에서도 쓰이는 파일은 실행된다. `import()` 가 여는 파일은 export 가 없거나 아무도 그
// export 를 읽지 않아도 실행되어야 하는데, 나뉜 출력에서 그 문장들이 사라졌다.
const files = {
  'package.json': '{"type":"module","sideEffects":false}',
  'silent.js': "console.log('silent runs');",
  'value.js': "export const value = 824; console.log('value runs');",
  'list.js': "export const list = [824]; console.log('list runs');",
  'below.js': "import { list } from './list.js'; console.log('below runs', list);",
  'barrel.js': "export * from './value.js'; console.log('barrel runs');",
  'load.js': "export const load = () => import('./silent.js');",
  'reader.js': "import { value } from './value.js'; export const read = () => value;",
};
const programs: Record<string, string> = {
  'without exports': "import('./silent.js').then(() => console.log('opened'));",
  'with an export that nobody reads': "import('./value.js').then(() => console.log('opened'));",
  'with an import of its own': "import('./below.js').then(() => console.log('opened'));",
  'that passes on another file':
    "import('./barrel.js').then((m) => console.log('opened', m.value));",
  'opened by another file':
    "import { load } from './load.js'; load().then(() => console.log('opened'));",
  'with a number that is also imported':
    "import { read } from './reader.js'; import('./value.js').then((m) => console.log(m.value === read()));",
  'read as a namespace':
    "import * as all from './barrel.js'; console.log(Object.keys(all).join());",
};

let cleanup: (() => unknown) | undefined;
beforeAll(() => init(process.env.ZNTC_NAPI_PATH));
afterAll(() => close());
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('a file of a package without side effects', () => {
  for (const [name, code] of Object.entries(programs)) {
    test(
      name,
      async () => {
        const fixture = await createFixture({ ...files, 'main.js': code });
        cleanup = fixture.cleanup;
        const expected = (await runNode(join(fixture.dir, 'main.js'))).stdout;
        for (const layout of OUTPUT_LAYOUTS) {
          for (const args of [[], ['--minify']]) {
            const actual = await buildAndRunEntries(fixture.dir, ['main.js'], layout, args);
            expect(actual, [...layout, ...args].join(' ')).toEqual([expected]);
          }
        }
      },
      60_000,
    );
  }

  test.each([
    ['preserveModules', { preserveModules: true }],
    ['splitting', { splitting: true }],
  ] as const)('is written the same after a change with %s', async (_, options) => {
    const fixture = await createFixture({
      ...files,
      'main.js': programs['with a number that is also imported'],
    });
    const dir = realpathSync(fixture.dir);
    const shared = { entryPoints: [join(dir, 'main.js')], format: 'esm', ...options } as const;
    const ready = Promise.withResolvers<unknown>();
    const events: WatchRebuildEvent[] = [];
    const handle = watch({
      ...shared,
      outdir: join(dir, 'out'),
      onReady: ready.resolve,
      onRebuild: (event) => events.push(event),
    });
    cleanup = async () => {
      handle.stop();
      await fixture.cleanup();
    };
    await ready.promise;
    for (const [i, text] of ['one', 'two'].entries()) {
      writeFileSync(
        join(dir, 'main.js'),
        `${programs['with a number that is also imported']} console.log('${text}');`,
      );
      for (let n = 0; n < 250 && events.length <= i; n++) await Bun.sleep(20);
      const fresh = await build({ ...shared, outdir: join(dir, 'out'), write: false });
      const written = readdirSync(join(dir, 'out')).filter((file) => file.endsWith('.js'));
      for (const file of fresh.outputFiles) {
        const name = file.path.split('/').at(-1)!;
        expect(written).toContain(name);
        expect(readFileSync(join(dir, 'out', name), 'utf8'), `${text} ${name}`).toBe(file.text);
      }
      expect(fresh.outputFiles.some((file) => file.text.includes('value runs'))).toBe(true);
    }
  });
});
