import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { mkdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

describe('a namespace that one file exports and another one reads', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  beforeAll(async () => {
    fixture = await createFixture({
      'package.json': '{}',
      'main.cjs': `const m = require('./index.js'); const { show } = require('./uses.js');
        console.log(m.All.a, Object.keys(m.All).join(), m.read(), show());`,
      'main.mjs': `import * as m from './index.js'; import { show } from './uses.js';
        console.log(m.All.a, Object.keys(m.All).join(), m.read(), show());`,
      'index.js': `import * as All from './values.js'; export { All }; export const read = () => All.b;`,
      // A function is outside of the factory, and so are the variables that it reads.
      'uses.js': `import * as all from './values.js'; export function show() { return Object.keys(all).length; }`,
      'values.js': 'export const a = 1; export const b = 2;',
    });
  });
  afterAll(() => fixture.cleanup());

  for (const entry of ['main.cjs', 'main.mjs']) {
    for (const format of ['esm', 'cjs']) {
      for (const flags of [[], ['--splitting'], ['--preserve-modules']]) {
        for (const minify of [[], ['--minify']]) {
          const options = [`--format=${format}`, ...flags, ...minify];
          test([entry, ...options].join(' '), async () => {
            const out = join(fixture.dir, entry + options.join(''));
            mkdirSync(out);
            const type = format === 'esm' ? 'module' : 'commonjs';
            writeFileSync(join(out, 'package.json'), JSON.stringify({ type }));
            const built = await runZntc([
              '--bundle',
              join(fixture.dir, entry),
              '--platform=node',
              ...options,
              ...(flags.length ? ['--outdir', out] : ['-o', join(out, 'main.js')]),
            ]);
            expect(built.exitCode, built.stderr).toBe(0);
            expect((await runNode(join(out, 'main.js'))).stdout).toBe('1 a,b 2 2');
          });
        }
      }
    }
  }
});
