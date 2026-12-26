import { describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

const FILES = {
  'legacy.js':
    "exports.self = this === exports; exports.v = 'legacy'; exports.n = arguments.length;",
  'plain.js': "module.exports = 'plain';",
  'esm.js':
    "import { v } from './legacy.js'; export const top = typeof this; export const both = v + 1;",
  'data.json': '{"key":"json"}',
  'entry.js': `const legacy = require('./legacy.js');
    import('./esm.js').then(({ top, both }) =>
      console.log(legacy.self, legacy.n, legacy.v, require('./plain.js'), require('./data.json').key, top, both));`,
};
const EXPECTED = 'true 5 legacy plain json undefined legacy1\n';

const TARGETS: Array<[string, string[]]> = [
  ['the browser', ['--platform=browser', '--format=iife']],
  ['ES5', ['--platform=browser', '--format=iife', '--target=es5']],
  ['React Native', ['--platform=react-native']],
  ['React Native 0.85', ['--platform=react-native', '--rn-version=0.85']],
];

describe('the wrapper of a module gets a plain function', () => {
  async function run(...options: string[]) {
    const fixture = await createFixture(FILES);
    try {
      const args = ['--bundle', 'entry.js', ...options, '-o', 'out.js'];
      const built = await runZntcInDir(fixture.dir, args);
      expect(built.exitCode, built.stderr).toBe(0);
      const child = spawnSync('node', ['out.js'], { cwd: fixture.dir, encoding: 'utf8' });
      expect(child.stderr + child.stdout).toBe(EXPECTED);
      return await Bun.file(join(fixture.dir, 'out.js')).text();
    } finally {
      await fixture.cleanup();
    }
  }

  test.each(TARGETS)('for %s', async (_name, options) => {
    for (const minify of [[], ['--minify']]) {
      const code = await run(...options, ...minify);
      expect(code).not.toMatch(/"[\w./]*(legacy|plain|esm|entry)\.js"/);
      expect(code).not.toContain('Object.keys(');
    }
  });

  // The registry of a development build reads the names.
  test.each(TARGETS)('development builds for %s run, also minified', async (_name, options) => {
    for (const minify of [[], ['--minify']])
      expect(await run('--dev', ...options, ...minify)).toMatch(/legacy\.js"/);
  });
});
