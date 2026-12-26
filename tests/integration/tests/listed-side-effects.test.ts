// "sideEffects" of a package names files that have to run. Statements of such a file without any
// effect are left out all the same when nobody reads them.
import { expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

const FILES = {
  'node_modules/pkg/package.json':
    '{"name":"pkg","type":"module","main":"index.js","sideEffects":["./index.js","./setup.js"]}',
  'node_modules/pkg/index.js': `import './setup.js'; import { heavy } from './heavy.js';
    const table = { text: 'GONE_TABLE' }; function helper() { return heavy() + table.text; } export const unread = () => helper();
    let count = 0; const up = () => ++count; up(); export const read = () => count;`,
  'node_modules/pkg/setup.js':
    "globalThis.ran = ['setup']; const quiet = 'GONE_QUIET'; export const other = () => quiet;",
  'node_modules/pkg/heavy.js': "export const heavy = () => 'GONE_HEAVY';",
  'main.mjs': "import { read } from 'pkg'; console.log(read(), ran.join());",
};

test.each([
  ['ES module', ['--format=esm']],
  ['minified', ['--format=esm', '--minify']],
  ['ES5', ['--format=iife', '--target=es5']],
  ['React Native', ['--platform=react-native']],
])('a listed file runs without what nobody reads: %s', async (_name, args) => {
  const fixture = await createFixture(FILES);
  try {
    const built = await runZntcInDir(fixture.dir, [
      '--bundle',
      'main.mjs',
      ...args,
      '-o',
      'out.mjs',
    ]);
    expect(built.exitCode, built.stderr).toBe(0);
    const child = spawnSync('node', ['out.mjs'], { cwd: fixture.dir, encoding: 'utf8' });
    expect(child.stderr + child.stdout).toBe('1 setup\n');
    expect(await Bun.file(join(fixture.dir, 'out.mjs')).text()).not.toContain('GONE');
  } finally {
    await fixture.cleanup();
  }
});
