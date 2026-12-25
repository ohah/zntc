import { describe, expect, test } from 'bun:test';
import { readdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

type Bin = 'zig' | 'js';

async function run(
  files: Record<string, string>,
  args: string[],
  entry = 'out/main.js',
  bin: Bin = 'zig',
) {
  const { dir, cleanup } = await createFixture({ 'package.json': '{"type":"module"}', ...files });
  try {
    const built = await runZntcInDir(
      dir,
      ['--bundle', join(dir, 'main.js'), '--outdir', 'out', '--splitting', '--format=esm', ...args],
      { bin },
    );
    const ran = Bun.spawnSync(['node', join(dir, entry)]);
    const outputs = readdirSync(join(dir, 'out'), { recursive: true }).map(String).sort();
    return { ...built, outputs, printed: (ran.stdout.toString() + ran.stderr.toString()).trim() };
  } finally {
    await cleanup();
  }
}

const read =
  'import { readFileSync } from "node:fs"; const read = (url) => readFileSync(url, "utf8");';

for (const bin of ['zig', 'js'] as const) {
  describe(`new URL(file, import.meta.url) (${bin})`, () => {
    test('the file is emitted and found, also a small one and a script', async () => {
      const result = await run(
        {
          'logo.svg': '<svg/>',
          'assets/deep.bin': 'DEEP',
          'script.js': 'raw("not bundled");',
          'main.js': `${read}
            console.log(read(new URL('./logo.svg', import.meta.url)));
            console.log(read(new URL("assets/deep.bin", import.meta.url)));
            console.log(read(new URL('./script.js', import.meta.url)));
            console.log(new URL('./logo.svg#icon', import.meta.url).hash);`,
        },
        ['--platform=node'],
        undefined,
        bin,
      );
      expect(result.exitCode, result.stderr).toBe(0);
      expect(result.printed).toBe('<svg/>\nDEEP\nraw("not bundled");\n#icon');
      expect(result.outputs.map((name) => name.replace(/-[0-9a-f]{8}/, ''))).toEqual([
        'deep.bin',
        'logo.svg',
        'main.js',
        'script.js',
      ]);
    });

    test('chunks and assets in folders find each other', async () => {
      const result = await run(
        {
          'logo.svg': '<svg/>',
          'lazy.js': `${read} export const text = read(new URL('./logo.svg', import.meta.url));`,
          'main.js': 'import("./lazy.js").then((lazy) => console.log(lazy.text));',
        },
        [
          '--platform=node',
          '--asset-names=media/[name]-[hash]',
          '--chunk-names=js/deep/[name]-[hash]',
        ],
        undefined,
        bin,
      );
      expect(result.exitCode, result.stderr).toBe(0);
      expect(result.printed).toBe('<svg/>');
      expect(result.outputs.some((name) => /^media.logo-[0-9a-f]{8}\.svg$/.test(name))).toBe(true);
    });

    test('a public path replaces the place of the output', async () => {
      const files = {
        'logo.svg': '<svg/>',
        'main.js': "console.log(new URL('./logo.svg', import.meta.url).href);",
      };
      const cdn = await run(files, ['--public-path=https://cdn.test/a/'], undefined, bin);
      expect(cdn.printed).toMatch(/^https:\/\/cdn\.test\/a\/logo-[0-9a-f]{8}\.svg$/);
      const root = await run(files, ['--public-path=/static/'], undefined, bin);
      expect(root.printed).toMatch(/^file:\/\/\/static\/logo-[0-9a-f]{8}\.svg$/);
    });
  });
}

test('what is not a file next to the source stays as it is', async () => {
  const source = `
    const urls = ['.', './', '../', './assets/', 'https://a.test/b.png', '/b.png', 'data:,x', '#a'];
    console.log(
      new URL('.', import.meta.url).href === new URL(urls[0], import.meta.url).href,
      new URL('./assets/', import.meta.url).pathname.endsWith('/out/assets/'),
      new URL('https://a.test/b.png', import.meta.url).href,
      new URL('/b.png', import.meta.url).href,
      new URL('./logo.svg', 'https://b.test/').href,
    );`;
  const files = { 'main.js': source, 'assets/index.js': '', 'index.js': '', 'logo.svg': '' };
  const result = await run(files, []);
  expect(result.exitCode, result.stderr).toBe(0);
  expect(result.stderr).not.toContain('warning');
  expect(result.outputs).toEqual(['main.js']);
  expect(result.printed).toBe(
    'true true https://a.test/b.png file:///b.png https://b.test/logo.svg',
  );
});

test('a file that does not exist is a warning and keeps its URL', async () => {
  const main = "console.log(new URL('./gone', import.meta.url).pathname.endsWith('/out/gone'));";
  // A module of the same name does not count: a URL has no extension to guess.
  const result = await run({ 'main.js': main, 'gone.js': '' }, []);
  expect(result.exitCode, result.stderr).toBe(0);
  expect(result.stderr).toMatch(/warning.*main\.js:1:21: Cannot find the file of new URL\(\)/);
  expect(result.outputs).toEqual(['main.js']);
  expect(result.printed).toBe('true');
});

test('a worker stays a worker and may use assets of its own', async () => {
  const result = await run(
    {
      'logo.svg': '<svg/>',
      'worker.js': `import { parentPort } from 'node:worker_threads'; ${read}
        parentPort.postMessage(read(new URL('./logo.svg', import.meta.url)));`,
      'main.js': `import { Worker } from 'node:worker_threads';
        new Worker(new URL('./worker.js', import.meta.url)).on('message', (m) => console.log(m));`,
    },
    ['--platform=node'],
  );
  expect(result.exitCode, result.stderr).toBe(0);
  expect(result.printed).toBe('<svg/>');
  expect(result.outputs.filter((name) => name.startsWith('worker'))).toHaveLength(1);
});

test('a classic script finds the file next to itself', async () => {
  const { dir, cleanup } = await createFixture({
    'logo.svg': '<svg/>',
    'main.js': "console.log(new URL('./logo.svg', import.meta.url).href);",
  });
  try {
    const built = await runZntcInDir(dir, [
      '--bundle',
      join(dir, 'main.js'),
      '--format=iife',
      '-o',
      'out.js',
    ]);
    expect(built.exitCode, built.stderr).toBe(0);
    const run = join(dir, 'run.cjs');
    writeFileSync(
      run,
      'globalThis.document = { currentScript: { src: "https://a.test/js/out.js" } }; require("./out.js");',
    );
    const ran = Bun.spawnSync(['node', run]);
    expect(ran.stdout.toString()).toMatch(/^https:\/\/a\.test\/js\/logo-[0-9a-f]{8}\.svg\n$/);
  } finally {
    await cleanup();
  }
});
