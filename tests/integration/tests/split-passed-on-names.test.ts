import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { buildAndRunEntries, createFixture, OUTPUT_LAYOUTS, runNode } from './helpers';

// Two files export the same name, and files that `import()` opens pass both on under other names.
const FILES = {
  'package.json': '{"type":"module"}',
  'one.js':
    "export const list = ['one']; export let count = 1; export const up = () => { count++; };",
  'two.js': "export const list = ['two']; export let count = 2; export default ['default'];",
  'imported.js': `
    import def, { list } from './two.js'; import { list as first, count, up } from './one.js';
    export { list as second, first, count, def as other }; export const read = () => { up(); return list.concat(first).join(); };`,
  'passed.js':
    "export { list as second, default } from './two.js'; export { list as first, count as passed } from './one.js';",
  'star.js': "export * from './two.js'; export { list as hidden } from './one.js';",
  'user.js': `
    import { list, count } from './one.js'; import def, { list as other, count as c } from './two.js';
    export const user = () => [list, other, def, count, c].join();`,
  'entry.js': `
    const show = (all) => console.log(JSON.stringify(all, Object.keys(all).sort()));
    Promise.all([import('./imported.js'), import('./passed.js'), import('./star.js'), import('./user.js')])
      .then(([imported, passed, star, user]) => { show(imported); show(passed); show(star); console.log(imported.read(), imported.count, passed.passed, user.user()); });`,
};

describe('names of other chunks that a chunk passes on', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  for (const layout of OUTPUT_LAYOUTS.filter(([kind]) => kind === 'splitting'))
    for (const args of [[], ['--minify'], ['--target=es5']])
      test([...layout, ...args].join(' '), async () => {
        const created = await createFixture(FILES);
        cleanup = created.cleanup;
        const [printed] = await buildAndRunEntries(created.dir, ['entry.js'], layout, args);
        expect(printed.trim()).toBe((await runNode(join(created.dir, 'entry.js'))).stdout.trim());
      });
});
