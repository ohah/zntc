import { afterEach, describe, expect, test } from 'bun:test';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// `import * as ns from './a.js'; export { ns }` 로 내보낸 객체는 번들 안에서 읽은 이름만 남았다. `--minify` 로
// 묶은 라이브러리는 빈 객체를 내보냈다.
const source = 'export const x = 1; export const y = { k: 2 }; export function f() { return 3; }';
const read = 'console.log(Object.keys(m.ns).sort().join(), m.ns.y.k, m.ns.f());';
const cases: Record<string, Record<string, string>> = {
  'only exported': { 'index.js': "import * as ns from './a.js'; export { ns };" },
  'one name used inside': {
    'index.js':
      "import * as ns from './a.js'; import { x } from './a.js'; export { ns }; export const own = ns.x + x;",
  },
  'as the default export too': {
    'index.js': "import * as ns from './a.js'; export { ns, ns as default };",
  },
  'of a file with export *': {
    'index.js': "import * as ns from './b.js'; export { ns };",
    'b.js': "export * from './a.js';",
  },
  'export * as': { 'index.js': "export * as ns from './a.js';" },
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('an exported namespace keeps all names', () => {
  for (const [name, files] of Object.entries(cases)) {
    for (const format of ['esm', 'cjs']) {
      test(`${name}: ${format}`, async () => {
        const fixture = await createFixture({
          ...files,
          'a.js': source,
          'app.js': `import('./index.js').then((m) => { ${read} });`,
        });
        cleanup = fixture.cleanup;
        const type = format === 'esm' ? 'module' : 'commonjs';
        writeFileSync(join(fixture.dir, 'package.json'), JSON.stringify({ type }));
        const bundle = async (entry: string, args: string[]) => {
          const out = join(fixture.dir, 'out', entry);
          const built = await runZntc([
            '--bundle',
            join(fixture.dir, entry),
            `--format=${format}`,
            '--platform=node',
            '-o',
            out,
            ...args,
          ]);
          expect(built.exitCode, built.stderr).toBe(0);
          return out;
        };
        const user = join(fixture.dir, 'out', 'user.js');
        for (const args of [[], ['--minify'], ['--minify-syntax']]) {
          await bundle('index.js', args);
          writeFileSync(
            user,
            format === 'esm'
              ? `import * as m from './index.js'; ${read}`
              : `const m = require('./index.js'); ${read}`,
          );
          expect((await runNode(user)).stdout, args.join()).toBe('f,x,y 2 3');
          // `import()` 로 여는 모듈도 어떤 이름이 쓰일지 알 수 없다.
          const app = await bundle('app.js', args);
          expect((await runNode(app)).stdout, args.join()).toBe('f,x,y 2 3');
        }
      });
    }
  }
});
