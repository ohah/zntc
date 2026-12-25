import { afterAll, beforeAll, expect, test } from 'bun:test';
import { readdirSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

let fixture: Awaited<ReturnType<typeof createFixture>>;
beforeAll(async () => {
  fixture = await createFixture({
    'package.json': '{}',
    'entry.js': "import { inside } from 'one'; export { outside } from 'pkg'; console.log(inside);",
    'package-only.js': "export { outside } from 'pkg';",
  });
});
afterAll(() => fixture.cleanup());
const build = (name: string, ...flags: string[]) =>
  runZntcInDir(fixture.dir, [
    '--bundle',
    join(fixture.dir, name),
    '--external',
    'pkg',
    '--external',
    'one',
    ...flags,
  ]);

test('preserved modules write no file for an external package', async () => {
  for (const platform of ['node', 'react-native']) {
    const out = join(fixture.dir, platform);
    const flags = ['--format=esm', '--preserve-modules', `--platform=${platform}`];
    const built = await build('entry.js', ...flags, '--outdir', out);
    expect(built.exitCode, built.stderr).toBe(0);
    expect(readdirSync(out).filter((name) => !name.startsWith('runtime'))).toEqual(['entry.js']);
  }
});

test('an IIFE refuses what it cannot load, also in an export', async () => {
  const flags = ['--format=iife', '-o', join(fixture.dir, 'iife.js')];
  const refused = await build('package-only.js', ...flags);
  expect(refused.exitCode).not.toBe(0);
  expect(refused.stderr).toContain('unresolved import "pkg" cannot be emitted in IIFE format');
  const named = await build(
    'package-only.js',
    ...flags,
    '--global-name=Lib',
    '--globals',
    'pkg=Pkg',
  );
  expect(named.exitCode, named.stderr).toBe(0);
});
