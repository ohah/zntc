import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { createFixture, runZntc } from './helpers';

// Linking expects valid programs. It failed with an error of its own, "InvalidCrossChunkExport"
// for example, and the mistake in the file was not reported.

const files = {
  'exported.js': 'export const same = 1;\nexport const same = 2;',
  'imports.js': "import { same } from './exported.js';\nconsole.log(same);",
  'function.js': 'function same() {}\nlet same;\nconsole.log(same);',
  'class.js': 'export class same {}\nexport class same {}',
};
const builds = {
  release: [],
  minified: ['--minify'],
  development: ['--dev'],
  split: ['--splitting'],
  preserved: ['--preserve-modules', '--format=cjs'],
  'React Native': ['--platform=react-native'],
  'React Native, development': ['--platform=react-native', '--dev'],
};

describe('a name that is declared twice', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  beforeAll(async () => {
    fixture = await createFixture(files);
  });
  afterAll(() => fixture.cleanup());

  for (const [name, args] of Object.entries(builds)) {
    test.each(Object.keys(files))(`${name}: %s`, async (entry) => {
      const { exitCode, stderr, stdout } = await runZntc([
        '--bundle',
        `${fixture.dir}/${entry}`,
        `--outdir`,
        `${fixture.dir}/out`,
        ...args,
      ]);
      expect(exitCode).toBe(1);
      const at = entry === 'imports.js' ? 'exported.js:2:' : `${entry}:2:`;
      expect(stderr + stdout).toContain(at);
      expect(stderr + stdout).toContain("Identifier 'same' has already been declared");
      expect(stderr + stdout).not.toContain('bundle failed');
    });
  }
});
