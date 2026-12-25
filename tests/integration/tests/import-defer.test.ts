import { expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntcInDir } from './helpers';

for (const [name, source, place] of [
  ['of a module', "import defer * as d from './d.js'; console.log('main', d.z);", 'main.mjs:1:26'],
  ['as a call', "\nimport.defer('./d.js').then((d) => console.log('main', d.z));", 'main.mjs:2:14'],
]) {
  test(`import defer ${name} says that the module runs right away`, async () => {
    const { dir, cleanup } = await createFixture({
      'd.js': "console.log('evaluated'); export const z = 1;",
      'main.mjs': source,
    });
    try {
      const args = ['--bundle', join(dir, 'main.mjs'), '--format=esm', '-o', 'out.mjs'];
      const built = await runZntcInDir(dir, args);
      expect(built.exitCode, built.stderr).toBe(0);
      expect(built.stderr).toContain(`${place}: 'import defer' is not supported`);
      expect((await runNode(join(dir, 'out.mjs'))).stdout).toBe('evaluated\nmain 1');
    } finally {
      await cleanup();
    }
  });
}
