import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// A package with `exports` can import itself by its name.
describe('a package that imports itself', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  beforeAll(async () => {
    fixture = await createFixture({
      'package.json':
        '{ "name": "app", "exports": { ".": "./main.cjs", "./own": "./src/own.js" } }',
      'src/own.js': "module.exports = 'own';",
      // The name is that of an installed package, too, in another version.
      'node_modules/app/package.json': '{ "name": "app", "exports": { "./own": "./other.js" } }',
      'node_modules/app/other.js': "module.exports = 'installed';",
      'node_modules/alias/package.json':
        '{ "name": "@scope/lib", "exports": { ".": "./index.js", "./part": "./part.js" } }',
      'node_modules/alias/index.js': "module.exports = require('@scope/lib/part');",
      'node_modules/alias/part.js': "module.exports = 'part';",
      'node_modules/@scope/lib/package.json': '{ "name": "@scope/lib", "main": "./part.js" }',
      'node_modules/@scope/lib/part.js': "module.exports = 'installed';",
      // Without `exports` the name means the installed package.
      'packages/plain/package.json': '{ "name": "plain" }',
      'packages/plain/part.js': "module.exports = 'wrong';",
      'packages/plain/index.js': "module.exports = require('plain/part');",
      'node_modules/plain/package.json': '{ "name": "plain" }',
      'node_modules/plain/part.js': "module.exports = 'plain';",
      'main.cjs': `console.log(require('app/own'), require('alias'), require('./packages/plain'));`,
    });
  });
  afterAll(() => fixture.cleanup());

  test.each(['node', 'browser'])('--platform=%s', async (platform) => {
    const out = join(fixture.dir, `${platform}.cjs`);
    const entry = join(fixture.dir, 'main.cjs');
    const args = ['--bundle', entry, '--format=cjs', `--platform=${platform}`, '-o', out];
    const built = await runZntc(args);
    expect(built.exitCode, built.stderr).toBe(0);
    expect((await runNode(out)).stdout).toBe('own part plain');
    expect((await runNode(entry)).stdout).toBe('own part plain');
  });
});
