import { describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntcInDir } from './helpers';

// `'./a' + '.js'` 나 값이 없는 템플릿은 빌드할 때 이미 정해진 경로다. 그대로 남겨서 번들에 파일이 없었고, 압축할 때는
// 접힌 뒤에 import 가 되어 `try` 안에 있다는 것을 몰랐다.
const FORMS = [
  ['--format=cjs', '--platform=node'],
  ['--format=esm', '--platform=node'],
  ['--format=esm', '--platform=browser'],
  ['--format=iife', '--platform=react-native', '--define:__DEV__=false'],
];

async function build(files: Record<string, string>, args: string[]) {
  const fixture = await createFixture(files);
  try {
    const out = args.includes('--format=esm') ? 'out.mjs' : 'out.cjs';
    const built = await runZntcInDir(fixture.dir, ['--bundle', 'entry.js', '-o', out, ...args]);
    if (built.exitCode !== 0) return { error: built.stderr };
    // A file that is not in the bundle is not there.
    for (const name of Object.keys(files)) await Bun.file(join(fixture.dir, name)).delete();
    return { output: (await runNode(join(fixture.dir, out))).stdout, warnings: built.stderr };
  } finally {
    await fixture.cleanup();
  }
}

describe('paths put together from constants', () => {
  for (const form of FORMS) {
    for (const args of [form, [...form, '--minify'], [...form, '--target=es5']]) {
      test(args.join(' '), async () => {
        const files = {
          'entry.js': `
            import { name } from './through.cjs';
            const all = [require('./a' + '.cjs'), require(\`./a.cjs\`), require(('./' + 'a') + (\`.c\` + "js")), name];
            let missing; try { require('./not-' + 'here.cjs'); } catch (error) { missing = error.code; }
            const later = () => { try { return require(\`./not-here-either.cjs\`); } catch (error) { return error.code; } };
            import('./b' + '.js').then(({ value }) => console.log(all.join(), missing, later(), value));`,
          'a.cjs': "module.exports = 'a';",
          'through.cjs': "module.exports = require('./named' + '.cjs');",
          'named.cjs': "exports.name = 'named';",
          'b.js': "export const value = 'b';",
        };
        const { output, error, warnings } = await build(files, args);
        expect(error).toBeUndefined();
        expect(output).toBe('a,a,a,named MODULE_NOT_FOUND MODULE_NOT_FOUND b');
        expect(warnings).not.toContain('string literal');
      });
    }
  }

  test.each([[[]], [['--minify']]])('a missing file is an error at the call %p', async (args) => {
    const files = { 'entry.js': "\n\nconsole.log(require('./not-' + 'here.cjs'));" };
    const { error } = await build(files, ['--format=cjs', '--platform=node', ...args]);
    expect(error).toContain('entry.js:3:13');
    expect(error).toContain('./not-here.cjs');
  });

  test('a path with a variable stays', async () => {
    const files = {
      'entry.js':
        "const name = ['path'][0]; console.log(require('node:' + name).posix.join('a', 'b'));",
    };
    const { output } = await build(files, ['--format=cjs', '--platform=node']);
    expect(output).toBe('a/b');
  });
});
