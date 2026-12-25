import { describe, expect, test } from 'bun:test';
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

const files = {
  'package.json': '{"type":"module"}',
  'dep.js': 'export const value = 1;',
  'devtools.js': 'console.log("devtools");',
  'main.js': `import { value } from './dep.js';
    if (import.meta.hot) {
      import.meta.hot.accept('./dep.js', () => console.log('accepted'));
      import('./devtools.js');
    }
    if (value && import.meta.hot) console.log('hot');
    else console.log('cold');
    import.meta.hot?.dispose(() => {});
    console.log(import.meta.hot?.data?.count ?? 'no data', typeof import.meta.hot);`,
};

describe('import.meta.hot outside of a dev build', () => {
  for (const flags of [
    ['--format=esm'],
    ['--format=esm', '--minify'],
    ['--format=esm', '--splitting'],
    ['--format=iife'],
    ['--format=cjs', '--platform=node'],
    ['--format=esm', '--define:FLAG=1'],
  ]) {
    test(`the code behind it is gone with ${flags.join(' ')}`, async () => {
      const { dir, cleanup } = await createFixture(files);
      try {
        const out = join(dir, 'out');
        const name = flags[0] === '--format=esm' ? 'main.js' : 'main.cjs';
        const target = flags.includes('--splitting') ? ['--outdir', out] : ['-o', join(out, name)];
        const built = await runZntc(['--bundle', join(dir, 'main.js'), ...flags, ...target]);
        expect(built.exitCode, built.stderr).toBe(0);
        const code = readdirSync(out).map((file) => readFileSync(join(out, file), 'utf8'));
        expect(code.join('\n')).not.toMatch(/accepted|devtools|import\.meta\.hot/);
        expect((await runNode(join(out, name))).stdout).toBe('cold\nno data undefined');
      } finally {
        await cleanup();
      }
    });
  }

  test('a define of the user comes first, and a single file keeps it', async () => {
    const { dir, cleanup } = await createFixture(files);
    try {
      const entry = join(dir, 'main.js');
      const defined = await runZntc([
        '--bundle',
        entry,
        '--format=esm',
        '--define:import.meta.hot=globalThis.hot',
      ]);
      expect(defined.stdout).toContain('globalThis.hot.accept');
      expect((await runZntc([entry])).stdout).toContain('import.meta.hot.accept');
    } finally {
      await cleanup();
    }
  });
});
