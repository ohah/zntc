import { afterEach, expect, test } from 'bun:test';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// 다시 내보내기만 하는 파일은 보존된 출력에 없을 수 있다. 그 파일이 이름 붙인 이름공간까지 함께 사라져
// 엔트리가 아무것도 내보내지 않았다. 값은 이름공간의 모듈에 있고, 그 모듈은 출력에 있다.
let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

test('a preserved file exports the namespace that a dropped file has named', async () => {
  const fixture = await createFixture({
    'package.json': '{"type":"module","sideEffects":false}',
    'index.js': "export { B as A } from './mid.js'; export * from './mid.js';",
    'mid.js': "export * as B from './a.js'; export { x } from './x.js';",
    'a.js': 'export const a = 1;',
    'x.js': 'export const x = 2;',
  });
  cleanup = fixture.cleanup;
  for (const args of [[], ['--minify']]) {
    const built = await runZntc([
      '--bundle',
      join(fixture.dir, 'index.js'),
      '--format=esm',
      '--preserve-modules',
      '--outdir',
      join(fixture.dir, 'out'),
      ...args,
    ]);
    expect(built.exitCode, built.stderr).toBe(0);
    const user = join(fixture.dir, 'user.js');
    writeFileSync(
      user,
      "import * as m from './out/index.js'; console.log(Object.keys(m).join(), m.A.a, m.B.a, m.x);",
    );
    expect((await runNode(user)).stdout, args.join()).toBe('A,B,x 1 1 2');
  }
});
