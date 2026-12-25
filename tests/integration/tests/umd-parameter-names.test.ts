import { expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// The parameters of the factory are named after the packages, which can have any character.
test.each(['umd', 'amd'])('names of external modules as parameters (%s)', async (format) => {
  const { dir, cleanup } = await createFixture({
    'package.json': '{}',
    'index.js':
      "import path from 'node:path'; import two from '2do'; import part from '@scope/pkg/a+b'; console.log(path, two, part);",
    'load.cjs': `globalThis.define = (names, factory) => factory(...names); globalThis.define.amd = {}; require('./out.js');`,
  });
  try {
    const names = ['node:path', '2do', '@scope/pkg/a+b'];
    const args = ['--bundle', join(dir, 'index.js'), `--format=${format}`, '--global-name=App'];
    const externals = names.flatMap((name) => ['--external', name]);
    const built = await runZntc([...args, ...externals, '-o', join(dir, 'out.js')]);
    expect(built.exitCode, built.stderr).toBe(0);
    expect((await runNode(join(dir, 'load.cjs'))).stdout).toBe(names.join(' '));
  } finally {
    await cleanup();
  }
});
