import { describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { createFixture } from './helpers';

describe('the start of a module', () => {
  // Only the JS API reports the errors of a module to ErrorUtils by default.
  test('a dependency is started without a function of its own', async () => {
    const fixture = await createFixture({
      'bad.js': 'log.push("bad"); throw new Error("broken");',
      'good.js': 'log.push("good"); export const good = 1;',
      'entry.js': `
        globalThis.log = [];
        globalThis.ErrorUtils = { reportFatalError: (error) => log.push(error.message) };
        require('./body.js');
        console.log(log.join());
      `,
      'body.js': "import './bad.js'; import { good } from './good.js'; log.push('body' + good);",
    });
    try {
      const core = join(import.meta.dir, '../../../packages/core/index.ts');
      const options = { entryPoints: ['entry.js'], platform: 'react-native', write: false };
      const script = `import { build } from ${JSON.stringify(core)};
        const result = await build(${JSON.stringify(options)});
        if (result.errors.length) throw new Error(JSON.stringify(result.errors));
        console.log(result.outputFiles[0].text);`;
      const built = spawnSync('bun', ['-e', script], { cwd: fixture.dir, encoding: 'utf8' });
      expect(built.stderr).toBe('');
      expect(built.stdout).toContain('reportFatalError');
      expect(built.stdout).not.toMatch(/__zntc_guarded\(\s*(function|\()/);
      const child = spawnSync('node', ['-e', built.stdout], { cwd: fixture.dir, encoding: 'utf8' });
      expect(child.stderr + child.stdout).toBe('bad,broken,good,body1\n');
    } finally {
      await fixture.cleanup();
    }
  });
});
