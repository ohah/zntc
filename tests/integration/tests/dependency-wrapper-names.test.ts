import { expect, test } from 'bun:test';
import { readFile } from 'node:fs/promises';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

test('private wrapper references stay short and distinct for nested copies of a dependency', async () => {
  const dependency = 'a-long-scoped-package-name';
  const common = 'node_modules/@test/' + dependency;
  const { dir, cleanup } = await createFixture({
    'package.json': '{"type":"module"}',
    'main.js': `
      const $i1 = 1, $e2 = 2, $r3 = 3;
      const a = import('./one/load.js');
      const b = import('./two/load.js');
      Promise.all([a, b]).then(([x,y]) => console.log(x.read(), y.read(), $i1+$e2+$r3));
    `,
    ...Object.fromEntries(
      ['one', 'two'].flatMap((name) => [
        [name + '/load.js', `export { read } from '@test/${dependency}';`],
        [name + '/' + common + '/package.json', '{"type":"module","main":"./deep/path/index.js"}'],
        [
          name + '/' + common + '/deep/path/index.js',
          `import value from "./value.cjs"; export function read(){return value}`,
        ],
        [name + '/' + common + '/deep/path/value.cjs', `module.exports = "${name}"`],
      ]),
    ),
  });
  try {
    let baseline: string | undefined;
    for (const jobs of [1, 4]) {
      const file = join(dir, 'out.cjs');
      const result = await runZntc([
        '--bundle',
        join(dir, 'main.js'),
        '--format=cjs',
        '--platform=node',
        '--jobs=' + jobs,
        '-o',
        file,
      ]);
      expect(result.exitCode).toBe(0);
      const text = await readFile(file, 'utf8');
      expect(text).not.toContain('a_long_scoped_package_name_deep_path');
      expect((await runNode(file)).stdout.trim()).toBe('one two 6');
      if (baseline !== undefined) expect(text).toBe(baseline);
      baseline = text;
    }
  } finally {
    await cleanup();
  }
});
