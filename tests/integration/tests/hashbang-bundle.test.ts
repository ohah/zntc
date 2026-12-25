/// A `#!` line is valid only as the first line of a file. A bundle keeps that of its
/// entry there and drops those of the other modules.
import { afterEach, expect, test } from 'bun:test';
import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runNode, runZntcInDir } from './helpers';
import { decodeMappings, lookupMapping } from './sourcemap-helpers';

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

const files = {
  'cli.js':
    '#!/usr/bin/env node\n"use strict";\nimport { x } from "./dep.js";\n' +
    'console.log("cli", x);\nexport const y = x;\n',
  'dep.js': '#!/usr/bin/env other\nexport const x = [1].length;\nconsole.log("dep");\n',
  'cli.cjs':
    '#!/usr/bin/env node\r\nconst dep = require("./dep.cjs");\nconsole.log("cli", dep.x);\nmodule.exports = dep;\n',
  'dep.cjs': '#!/usr/bin/env other\nconsole.log("dep");\nexports.x = 1;\n',
};

const modes: [name: string, entry: string, args: string[], output: string][] = [
  ['esm', 'cli.js', ['--format=esm', '-o', 'out.mjs'], 'out.mjs'],
  ['cjs', 'cli.js', ['--format=cjs', '-o', 'out.cjs'], 'out.cjs'],
  ['iife', 'cli.js', ['--format=iife', '-o', 'out.cjs'], 'out.cjs'],
  ['umd', 'cli.js', ['--format=umd', '--global-name=Lib', '-o', 'out.cjs'], 'out.cjs'],
  ['minified', 'cli.js', ['--format=esm', '--minify', '-o', 'out.mjs'], 'out.mjs'],
  [
    'splitting esm',
    'cli.js',
    ['--format=esm', '--splitting', '--outdir', 'out', '--out-extension:.js=.mjs'],
    'out/cli.mjs',
  ],
  [
    'splitting cjs',
    'cli.js',
    ['--format=cjs', '--splitting', '--outdir', 'out', '--out-extension:.js=.cjs'],
    'out/cli.cjs',
  ],
  [
    'splitting iife',
    'cli.js',
    ['--format=iife', '--splitting', '--outdir', 'out', '--out-extension:.js=.cjs'],
    'out/cli.cjs',
  ],
  [
    'preserve-modules esm',
    'cli.js',
    ['--format=esm', '--preserve-modules', '--outdir', 'out', '--out-extension:.js=.mjs'],
    'out/cli.mjs',
  ],
  [
    'preserve-modules cjs',
    'cli.js',
    ['--format=cjs', '--preserve-modules', '--outdir', 'out', '--out-extension:.js=.cjs'],
    'out/cli.cjs',
  ],
  [
    'CommonJS entry, esm',
    'cli.cjs',
    ['--format=esm', '--platform=node', '-o', 'out.mjs'],
    'out.mjs',
  ],
  [
    'CommonJS entry, cjs',
    'cli.cjs',
    ['--format=cjs', '--platform=node', '-o', 'out.cjs'],
    'out.cjs',
  ],
  [
    'CommonJS entry, preserve-modules cjs',
    'cli.cjs',
    [
      '--format=cjs',
      '--platform=node',
      '--preserve-modules',
      '--outdir',
      'out',
      '--out-extension:.js=.cjs',
    ],
    'out/cli.cjs',
  ],
];

const outputs = (path: string): string[] =>
  statSync(path).isDirectory()
    ? readdirSync(path)
        .filter((name) => !name.endsWith('.map'))
        .map((name) => join(path, name))
    : [path];

for (const [name, entry, args, output] of modes) {
  for (const banner of ['', '/* banner */', '#!/usr/bin/env -S node --no-warnings']) {
    test(`${name}${banner && `, banner ${banner}`}`, async () => {
      const fx = await createFixture(files);
      cleanup = fx.cleanup;
      const build = await runZntcInDir(fx.dir, [
        '--bundle',
        entry,
        ...args,
        '--sourcemap',
        ...(banner && [`--banner:js=${banner}`]),
      ]);
      expect(build.exitCode, build.stderr).toBe(0);
      const file = join(fx.dir, output);
      const code = readFileSync(file, 'utf8');
      const lines = code.split('\n');
      const facade = !existsSync(`${file}.map`);
      expect(lines[0]).toBe(banner.startsWith('#!') && !facade ? banner : '#!/usr/bin/env node');
      for (const path of outputs(join(fx.dir, output.split('/')[0]))) {
        const rest = readFileSync(path, 'utf8').split('\n').slice(1).join('\n');
        expect(rest).not.toContain('#!');
      }
      expect((await runNode(file)).stdout).toBe('dep\ncli 1');

      // The file of a preserved CommonJS entry only calls the module next to it.
      if (facade) return;
      const map = JSON.parse(readFileSync(`${file}.map`, 'utf8'));
      const line = lines.findIndex((text) => text.includes('console.log("cli"'));
      const position = lookupMapping(
        decodeMappings(map.mappings),
        line,
        lines[line].indexOf('console.log("cli"'),
      )!;
      const source = files[entry as keyof typeof files].split('\n')[position.srcLine];
      expect(source.slice(position.srcCol)).toStartWith('console.log("cli"');
    });
  }
}

test('directives of an entry follow its #! line', async () => {
  const fx = await createFixture({
    'cli.js':
      '#!/usr/bin/env node\n"use strict";\n"use client";\nconsole.log((function () { return this; })());\n',
  });
  cleanup = fx.cleanup;
  for (const args of [[], ['--minify'], ['--splitting']]) {
    const build = await runZntcInDir(fx.dir, [
      '--bundle',
      'cli.js',
      '--format=esm',
      '--outdir',
      'out',
      ...args,
    ]);
    expect(build.exitCode, build.stderr).toBe(0);
    const name = readdirSync(join(fx.dir, 'out')).find((path) => path.endsWith('.js'))!;
    const code = readFileSync(join(fx.dir, 'out', name), 'utf8');
    expect(code).toStartWith('#!/usr/bin/env node\n"use strict";\n"use client";\n');
  }
});
