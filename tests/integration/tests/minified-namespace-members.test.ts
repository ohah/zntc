import { expect, test } from 'bun:test';
import { join } from 'node:path';
import { buildAndRunEntries, createFixture, runNode } from './helpers';

test('small disjoint reads from a large namespace keep direct, nested and receiver semantics', async () => {
  const members = Array.from({ length: 96 }, (_, i) => `export function key${i}(){ return ${i}; }`);
  const { dir, cleanup } = await createFixture({
    'package.json': '{"type":"module"}',
    'members.js': members.join('\n'),
    'api.js': `
      export * from './members.js';
      export { key47 as 별칭 } from './members.js';
      export * as nested from './members.js';
      export const config = { level: { count: 7 } };
      export function read() { return this.key53(); }
    `,
    'barrel.js': "export * as api from './api.js';",
    'first.js': `
      import { api } from './barrel.js';
      export const first = [api.key0(), api?.별칭(), api.config.level.count, api.nested.key88()];
    `,
    'second.js': `
      import * as ns from './api.js';
      export const second = [ns.key95(), ns.nested.key22(), ns.key1()];
    `,
    'index.js': `
      import { first } from './first.js';
      import { second } from './second.js';
      console.log(first, second);
    `,
    'receiver.js': "import { api } from './barrel.js'; console.log(api.read());",
    'object.js': `
      import * as ns from './api.js';
      const name = 'key' + Object.keys(ns).indexOf('config');
      console.log(Object.keys(ns).length, ns[name]());
    `,
  });
  try {
    const entries = ['index.js', 'receiver.js', 'object.js'];
    const expected = [];
    for (const entry of entries) expected.push((await runNode(join(dir, entry))).stdout);
    const args = ['--minify', '--sourcemap', '--jobs=2'];
    expect(await buildAndRunEntries(dir, entries, ['splitting', 'esm'], args)).toEqual(expected);
    expect(await buildAndRunEntries(dir, ['index.js'], ['single', 'esm'], args)).toEqual([
      expected[0],
    ]);
  } finally {
    await cleanup();
  }
}, 30_000);
