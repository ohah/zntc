import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntcInDir } from './helpers';

// A library for React Native keeps its files. What starts a file behind a barrel has to stand in front of
// the question whether a variable has its value.
describe('barrels in a React Native library', () => {
  const barrels: Record<string, string> = {
    star: "export * from './local.js';",
    named: "export { count, bump, fixed, make, Box, default } from './local.js';",
    passed:
      "import value, { count, bump, fixed, make, Box } from './local.js'; export { count, bump, fixed, make, Box, value as default };",
    'star of a star': "export * from './star.js';",
  };
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  beforeAll(async () => {
    const files: Record<string, string> = {
      'package.json': '{}',
      'zntc.config.json': '{ "entryErrorGuard": false }',
      'local.js':
        "export let count = 1; export function bump() { return ++count; } export const fixed = 'fixed'; export function make() { return fixed; } export class Box { size = count; } export default count + 10;",
    };
    for (const [title, code] of Object.entries(barrels)) {
      const name = title.replaceAll(' ', '-');
      files[`${name}.js`] = code;
      const has = title.includes('star') ? 'undefined' : 'all.default';
      files[`use-${name}.js`] =
        `import { count, bump, fixed, make, Box } from './${name}.js'; import * as all from './${name}.js';
        console.log(count, bump(), count, fixed, make(), new Box().size, all.count, ${has});`;
      files[`first-${name}.js`] = `import { count } from './${name}.js'; console.log(count);`;
    }
    fixture = await createFixture(files);
  });
  afterAll(() => fixture.cleanup());

  test.each(Object.keys(barrels))('%s', async (title) => {
    const name = title.replaceAll(' ', '-');
    const last = title.includes('star') ? 'undefined' : '11';
    for (const format of ['cjs', 'esm']) {
      for (const flags of [['--preserve-modules'], ['--preserve-modules', '--minify'], []]) {
        const out = join(fixture.dir, 'out', format + flags.join(''));
        for (const [entry, shown] of [
          ['use', `1 2 2 fixed fixed 2 2 ${last}`],
          ['first', '1'],
        ]) {
          const file = `${entry}-${name}.js`;
          const flagsOfAll = ['--platform=react-native', `--format=${format}`, ...flags];
          const target = flags.length > 0 ? ['--outdir', out] : ['-o', join(out, file)];
          const built = await runZntcInDir(fixture.dir, [
            '--bundle',
            file,
            ...flagsOfAll,
            ...target,
          ]);
          expect(built.exitCode, built.stderr).toBe(0);
          await Bun.write(
            join(out, 'package.json'),
            `{ "type": "${format === 'esm' ? 'module' : 'commonjs'}" }`,
          );
          expect((await runNode(join(out, file))).stdout, flagsOfAll.join(' ')).toBe(shown);
        }
      }
    }
  });
});
