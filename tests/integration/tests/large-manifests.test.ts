import { afterEach, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';

import { createFixture, runZntc } from './helpers';

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

async function bundleAndRun(files: Record<string, string>): Promise<string> {
  const fixture = await createFixture(files);
  cleanup = fixture.cleanup;
  const out = join(fixture.dir, 'out.cjs');
  const built = await runZntc([
    '--bundle',
    join(fixture.dir, 'main.js'),
    '--format=cjs',
    '-o',
    out,
  ]);
  expect(built.exitCode, built.stderr.slice(0, 500)).toBe(0);
  return spawnSync('node', [out], { encoding: 'utf8' }).stdout.trim();
}

test('a package.json with an export for each of 25,000 files', async () => {
  const exports: Record<string, string> = {};
  for (let i = 0; i < 25_000; i++)
    exports['./icon-with-a-long-name-' + i] =
      './data/icon-with-a-long-name-and-folder-' + i + '.js';
  const manifest = JSON.stringify({ name: 'icons', type: 'module', exports });
  expect(manifest.length).toBeGreaterThan(1.5 * 1024 * 1024);
  const output = await bundleAndRun({
    'main.js': "import icon from 'icons/icon-with-a-long-name-24999'; console.log(icon);",
    'node_modules/icons/package.json': manifest,
    'node_modules/icons/data/icon-with-a-long-name-and-folder-24999.js':
      "export default 'last icon';",
  });
  expect(output).toBe('last icon');
});

test('a JSON file of more than 10 MiB', async () => {
  const output = await bundleAndRun({
    'main.js': "import data from './data.json'; console.log(data.text.length, data.last);",
    'data.json': JSON.stringify({ text: 'x'.repeat(11 * 1024 * 1024), last: 'end' }),
  });
  expect(output).toBe(String(11 * 1024 * 1024) + ' end');
});
