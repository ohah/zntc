import { expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

const FILES = {
  'package.json': '{"type":"module"}',
  'one.js': "globalThis.log = ['one']; export default log.concat('value').join();",
  'two.js': "log.push('two'); const two = () => log.length; export default two;",
  // Only the getters of this module read the two variables.
  'index.js':
    "export { default as one } from './one.js'; export { default as two } from './two.js';",
  'import.js':
    "import('./index.js').then((all) => console.log(Object.keys(all).join(), all.one, all.two()));",
  'require.js':
    "const all = require('./index.js'); console.log(Object.keys(all).join(), all.one, all.two());",
};

test.each([
  ['import()', 'import.js', ['--format=iife']],
  ['import() in ES5', 'import.js', ['--format=iife', '--target=es5']],
  ['require()', 'require.js', ['--format=cjs']],
  ['React Native', 'require.js', ['--platform=react-native']],
])(
  'minifying shortens the variable of a default export that is only passed on: %s',
  async (_name, entry, args) => {
    const fixture = await createFixture(FILES);
    try {
      const built = await runZntcInDir(fixture.dir, [
        '--bundle',
        entry,
        ...args,
        '--minify',
        '-o',
        'out.cjs',
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      const run = spawnSync('node', ['out.cjs'], { cwd: fixture.dir, encoding: 'utf8' });
      expect(run.stderr + run.stdout).toBe('one,two one,value 2\n');
      expect(await Bun.file(join(fixture.dir, 'out.cjs')).text()).not.toContain('_default');
    } finally {
      await fixture.cleanup();
    }
  },
);
