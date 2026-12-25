import { describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

async function run(files: Record<string, string>, ...options: string[]) {
  const fixture = await createFixture(files);
  try {
    const built = await runZntcInDir(fixture.dir, [
      '--bundle',
      'entry.js',
      '--define:__DEV__=false',
      ...options,
      '-o',
      'out.js',
    ]);
    expect(built.exitCode, built.stderr).toBe(0);
    const child = spawnSync('node', ['-e', "globalThis.global = globalThis; require('./out.js')"], {
      cwd: fixture.dir,
      encoding: 'utf8',
    });
    const code = await Bun.file(join(fixture.dir, 'out.js')).text();
    return { output: child.stderr + child.stdout, code };
  } finally {
    await fixture.cleanup();
  }
}

const RN = '--platform=react-native';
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

  test('the helpers of lowered code are ready without a start', async () => {
    const { output, code } = await run(
      {
        'base.js': 'export class Base { name = "base"; static make() { return new this(); } }',
        'derived.js':
          "import { Base } from './base.js'; export class Derived extends Base { constructor() { super(); this.kind = 'derived'; } }",
        'entry.js': `
          import { Derived } from './derived.js';
          async function main() { const { name, kind } = await Derived.make(); console.log(name, kind); }
          main();
        `,
      },
      RN,
    );
    expect(output).toBe('base derived\n');
    expect(code).toContain('__extends');
    expect(code).not.toMatch(/init_(extends|class_call_check|call_super|public_field|async)\b/);
  });
});
