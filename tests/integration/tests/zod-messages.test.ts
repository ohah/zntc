import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, linkNodeModules, runNode, runZntcInDir } from './helpers';

// zod sets the texts of its errors with `config(en());` in a file through which its names only pass, and
// its package.json says "sideEffects": false. Without that call every error is "Invalid input".
const imports = {
  'import { z }': "import { z } from 'zod';",
  'import * as z': "import * as z from 'zod';",
  'import z': "import z from 'zod';",
};
const forms = [
  ['--format=esm'],
  ['--format=esm', '--minify'],
  ['--format=esm', '--minify', '--splitting'],
  ['--format=cjs', '--target=es5'],
  ['--platform=react-native', '--minify'],
];

describe('the texts of the errors of zod', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  beforeAll(async () => {
    const use = "console.log(z.string().min(3).safeParse('a').error.issues[0].message);";
    const files = Object.values(imports).map((line, i) => [`main${i}.mjs`, `${line} ${use}`]);
    fixture = await createFixture(Object.fromEntries(files));
    await linkNodeModules(fixture.dir, ['zod']);
  });
  afterAll(() => fixture.cleanup());

  for (const [i, name] of Object.keys(imports).entries()) {
    test(
      name,
      async () => {
        const entry = `main${i}.mjs`;
        const { stdout: expected } = await runNode(join(fixture.dir, entry));
        expect(expected).toContain('Too small');
        for (const [j, form] of forms.entries()) {
          const out = `out${i}${j}`;
          const split = form.includes('--splitting');
          const args = split ? ['--outdir', out] : ['-o', `${out}/main${i}.js`];
          const built = await runZntcInDir(fixture.dir, ['--bundle', entry, ...form, ...args]);
          expect(built.exitCode, built.stderr).toBe(0);
          const type = form.includes('--format=esm') ? 'module' : 'commonjs';
          writeFileSync(join(fixture.dir, out, 'package.json'), JSON.stringify({ type }));
          const { stdout } = await runNode(join(fixture.dir, out, `main${i}.js`));
          expect(stdout, form.join(' ')).toBe(expected);
        }
      },
      120_000,
    );
  }
});
