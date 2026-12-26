import { afterEach, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

// ES5 로 낮춘 default 는 원본의 선언과 이어지지 않아서, 그것을 넘기는 파일이 선언만 된 변수(undefined)나 없는
// 변수를 읽었다.
test('a preserved CommonJS file passes on a default that is lowered', async () => {
  const fixture = await createFixture({
    'src/value.js': "export default 'value'; export const x = 1;",
    'src/function.js': 'export default () => "arrow";',
    'src/class.js': 'export default class { m() { return "class"; } }',
    'src/index.js':
      "export { default as value, x } from './value.js'; export { default as f } from './function.js'; export { default as C } from './class.js'; export { default } from './value.js';",
    'use.cjs':
      "const m = require('./out/index.js'); console.log(m.value, m.x, m.f(), new m.C().m(), m.default, Object.keys(m).sort().join());",
  });
  cleanup = fixture.cleanup;
  for (const target of ['es5', 'es2015', 'es2022']) {
    for (const args of [[], ['--minify']]) {
      const built = await runZntc([
        '--bundle',
        join(fixture.dir, 'src/index.js'),
        '--preserve-modules',
        '--format=cjs',
        '--platform=node',
        `--target=${target}`,
        ...args,
        '--outdir',
        join(fixture.dir, 'out'),
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      expect(
        (await runNode(join(fixture.dir, 'use.cjs'))).stdout,
        [target, ...args].join(' '),
      ).toBe('value 1 arrow class value C,default,f,value,x');
    }
  }
});
