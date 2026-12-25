import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// `export * from` passes every name on but the default, whatever kind of file is behind it.
describe('the default of a file behind export *', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  beforeAll(async () => {
    fixture = await createFixture({
      'module.js': 'export const a = 1; export default 5;',
      'common.cjs': 'exports.a = 1; exports.default = 5;',
      'star-module.js': "export * from './module.js';",
      'star-common.js': "export * from './common.cjs';",
      'nested.js': "export * from './star-common.js'; export const b = 2;",
      'own-module.js': "export * from './module.js'; export { a as default } from './module.js';",
      'own-common.js': "export * from './common.cjs'; export default 'own';",
      'right.js': `import one, { a } from './own-module.js'; import own, { a as c } from './own-common.js';
        import { a as d } from './nested.js'; console.log(one, a, own, c, d);`,
    });
  });
  afterAll(() => fixture.cleanup());

  test.each(['star-module', 'star-common', 'nested'])('is no export of %s.js', async (barrel) => {
    for (const [name, code] of [
      ['import', `import x from './${barrel}.js'; console.log(x);`],
      ['export', `export { default } from './${barrel}.js';`],
    ]) {
      const entry = join(fixture.dir, `${name}-${barrel}.js`);
      await Bun.write(entry, code);
      const built = await runZntc(['--bundle', entry, '--format=esm', '-o', `${entry}.out.mjs`]);
      expect(built.exitCode, name).not.toBe(0);
      expect(built.stderr).toContain('No matching export "default"');
    }
  });

  test('comes from an export of its own', async () => {
    const out = join(fixture.dir, 'right.out.mjs');
    const args = ['--bundle', join(fixture.dir, 'right.js'), '--format=esm', '-o', out];
    const built = await runZntc(args);
    expect(built.exitCode, built.stderr).toBe(0);
    expect((await runNode(out)).stdout).toBe('1 1 own 1 1');
  });
});
