import { afterEach, describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { buildAndRunEntries, createFixture, OUTPUT_LAYOUTS } from './helpers';

// A namespace that reaches an importer through other files. Where the names of
// the last file are read as a whole, the bundle named a variable that does not
// exist, or another one with that name: `tokenTypes` of `css-tree`. Node runs the
// sources for the expected output.
const FILES = {
  'package.json': '{"type":"module"}',
  'types.js': 'export const EOF = 0; export const Ident = 1;',
  'index.js': "export * as tokenTypes from './types.js'; export { b } from './b.js';",
  'b.js': 'export const b = 5;',
  'named.js':
    "export { tokenTypes, b } from './index.js'; export { tokenTypes as again } from './index.js';",
  'star.js': "export * from './index.js';",
  'local.js': "import { tokenTypes } from './index.js'; export { tokenTypes };",
  'own.js': "import * as tokenTypes from './types.js'; export { tokenTypes };",
  'passed.js': "export { tokenTypes } from './own.js';",
  'default.js': "export { tokenTypes as default } from './own.js';",
};
const SHOW = `function show(m) {
  const text = (v) => (typeof v === 'object' ? '{' + Object.keys(v).map((k) => k + v[k]) + '}' : v);
  console.log(Object.keys(m).sort().map((k) => k + ':' + text(m[k])).join(' '));
}
const tokenTypes = 'wrong';
globalThis.other = tokenTypes;
`;

describe('a namespace behind other files', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  const files = Object.keys(FILES).filter((f) => !['package.json', 'types.js', 'b.js'].includes(f));
  for (const layout of OUTPUT_LAYOUTS) {
    for (const args of [[], ['--minify']]) {
      test(
        [...layout, ...args].join(' '),
        async () => {
          const created = await createFixture(FILES);
          cleanup = created.cleanup;
          for (const file of files) {
            const loads = [`import * as m from './${file}'; show(m);`];
            // A CommonJS file shows more names to `import()`, or its default alone.
            if (layout[1] === 'esm' || (layout[0] !== 'preserve-modules' && file !== 'default.js'))
              loads.push(`import('./${file}').then(show);`);
            for (const load of loads) {
              await Bun.write(join(created.dir, 'entry.js'), SHOW + load);
              const node = spawnSync('node', [join(created.dir, 'entry.js')], { encoding: 'utf8' });
              expect(node.status, node.stderr).toBe(0);
              const [output] = await buildAndRunEntries(created.dir, ['entry.js'], layout, args);
              expect(output.trim(), load).toBe(node.stdout.trim());
            }
          }
        },
        60_000,
      );
    }
  }
});
