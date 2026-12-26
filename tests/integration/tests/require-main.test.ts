import { describe, expect, test } from 'bun:test';
import { mkdir } from 'node:fs/promises';
import { join } from 'node:path';
import { createFixture, runNode, runZntcInDir } from './helpers';

// `if (require.main === module) start()` 는 파일을 직접 실행했을 때만 참이다. 번들 안에서 `module` 은 감싼 함수의 것이라
// 언제나 거짓이었고, CommonJS 로 쓴 명령은 번들하면 아무 일도 하지 않았다.
const files = {
  'cli.cjs': `
    const library = require('./library.cjs');
    if (require.main === module) console.log('started');
    if (module != require.main) console.log('loaded');
    module.exports = library;`,
  'library.cjs': `
    if (typeof require !== 'undefined' && require.main === module) console.log('the library was started');
    exports.name = 'library';`,
  'user.cjs': "console.log(require('./out/cli.cjs').name);",
  'user.mjs': "import cli from './out/cli.mjs'; console.log(cli.name);",
};

describe('require.main === module', () => {
  for (const [form, script, args] of [
    ['cjs', 'cli.cjs', ['--format=cjs']],
    ['esm', 'cli.mjs', ['--format=esm']],
  ] as const) {
    for (const variant of [[], ['--minify'], ['--target=es5']]) {
      test([form, ...variant].join(' '), async () => {
        const fixture = await createFixture(files);
        try {
          await mkdir(join(fixture.dir, 'out'));
          const out = join('out', script);
          const options = ['--platform=node', ...args, ...variant, '-o', out];
          const built = await runZntcInDir(fixture.dir, ['--bundle', 'cli.cjs', ...options]);
          expect(built.exitCode, built.stderr).toBe(0);
          expect((await runNode(join(fixture.dir, out))).stdout).toBe('started');
          const user = script.replace('cli', 'user');
          expect((await runNode(join(fixture.dir, user))).stdout).toBe('loaded\nlibrary');
        } finally {
          await fixture.cleanup();
        }
      });
    }
  }
});
