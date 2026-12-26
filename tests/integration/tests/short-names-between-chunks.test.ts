import { afterEach, describe, expect, test } from 'bun:test';
import { readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { buildAndRunEntries, createFixture, OUTPUT_LAYOUTS, runNode, runZntc } from './helpers';

const FILES: Record<string, string> = {
  'package.json': '{"type":"module"}',
  // Both pages import from it, so it becomes a chunk of its own.
  'shared.js': `
    export let counter = 0; export const increase = () => { counter++; return counter; };
    export const firstList = [1, 2], secondList = [3]; export default function describeAll(...all) { return all.join('-'); }
    export class Something { static label = 'something'; }`,
  'common.cjs': "exports.commonValue = 'common'; exports.of = (...all) => all.length;",
  'left.js': `
    import describeAll, { counter, increase, firstList, Something } from './shared.js'; import { commonValue, of } from './common.cjs';
    export const left = (aB, t, e, n) => { increase(); return describeAll(counter, firstList.length, Something.label, commonValue, of(aB, t, e, n)); };
    export { firstList as listed }; export default 'left default'; export let live = 0; export const change = () => { live++; };`,
  'right.js': `
    import * as everything from './shared.js'; import { live, change, left } from './left.js'; import common from './common.cjs';
    export const right = () => { change(); return [Object.keys(everything).join(), live, left(1), common.commonValue].join(' '); };`,
  // `eval` can read the names of its file, and these have two characters like the new ones.
  'reads.js': `
    import { increase, secondList } from './shared.js'; const names = {}; ${Array.from('etnriaosclu', (c) => `var ${c}t = '${c}t', ${c}e = '${c}e';`).join(' ')}
    export const reads = (code) => eval(code) + secondList.length + typeof increase;`,
  'entry.js': `
    import { increase } from './shared.js'; export const own = 'own'; increase(); const keys = (all) => Object.keys(all).sort().join();
    const [a, b, c] = await Promise.all([import('./left.js'), import('./right.js'), import('./reads.js')]);
    console.log(keys(a), keys(b), keys(c)); console.log(a.left(1, 2), b.right(), a.live, a.default, c.reads('et + rt'), own);`,
};
// The formats without `import` have no top-level await.
const START = FILES['entry.js'].replace(
  /const \[a, b, c\] = await (.*);\n([\s\S]*)$/,
  '$1.then(([a, b, c]) => {$2});',
);

describe('names between chunks with --minify', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  for (const layout of OUTPUT_LAYOUTS.filter(([kind]) => kind === 'splitting'))
    for (const args of [['--minify'], ['--minify-identifiers'], ['--minify', '--target=es5']])
      test([...layout, ...args].join(' '), async () => {
        const created = await createFixture({ ...FILES, 'entry.js': START });
        cleanup = created.cleanup;
        const native = (await runNode(join(created.dir, 'entry.js'))).stdout;
        expect(native).toContain('change,default,left,listed,live');
        const [printed] = await buildAndRunEntries(created.dir, ['entry.js'], layout, args);
        expect(printed.trim()).toBe(native.trim());
        const out = join(
          created.dir,
          readdirSync(created.dir).find((name) => name.startsWith('out-'))!,
        );
        if (layout[1] !== 'esm') return;
        // The names of chunks that no `import()` opens are short. Only the object with all names of
        // `shared.js` keeps its own.
        for (const name of readdirSync(out)) {
          if (!name.startsWith('chunk-') || !name.endsWith('.js')) continue;
          const [, list] = readFileSync(join(out, name), 'utf8').match(/export ?\{([^}]*)\}/)!;
          for (const item of list.split(','))
            expect(item.split(' as ').at(-1)!.trim()).toMatch(
              /^([\w$]{1,3}|\$\w+(\$\d)?|shared_ns)$/,
            );
        }
      });

  test('a new export renames nothing in the other chunks', async () => {
    const created = await createFixture({
      ...FILES,
      'extra.js': "export const extra = 'extra';",
      'one.js': "export const one = () => 'one';",
      'two.js': "export const two = () => 'two';",
    });
    cleanup = created.cleanup;
    const build = async () => {
      const out = join(created.dir, 'out');
      const built = await runZntc([
        ...[
          '--bundle',
          join(created.dir, 'entry.js'),
          '--splitting',
          '--minify',
          '--outdir',
          out,
          '--clean',
        ],
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      return readdirSync(out);
    };
    const before = await build();
    for (const page of ['one', 'two'])
      writeFileSync(
        join(created.dir, `${page}.js`),
        `import { extra } from './extra.js'; export const ${page} = () => extra;`,
      );
    writeFileSync(
      join(created.dir, 'entry.js'),
      FILES['entry.js'] + "import('./one.js'); import('./two.js');",
    );
    const after = await build();
    // Two pages and what they share are new. The names of files contain a hash of their text.
    expect(before.length).toBeGreaterThan(4);
    expect(before.filter((name) => !after.includes(name))).toEqual([]);
    expect(after.filter((name) => !before.includes(name))).toHaveLength(3);
  });
});
