import { describe, expect, test } from 'bun:test';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

const files = {
  'plain.cjs': 'module.exports = "plain";',
  'object.cjs': 'module.exports = { default: "inner", named: "object" };',
  'other.cjs': 'exports.named = "other"; exports["not-a-name"] = "quoted";',
  'file.txt': 'text',
  'data.json': '{"a":1}',
  'icon.png': 'png',
  'small.png': 'png',
  // Names that the entry also needs for the values it exports.
  'local.js': 'const _default = "own"; const named = "own"; export const own = _default + named;',
  'index.js': `export { default as plain } from './plain.cjs';
    export { default as object, default as again, named as first } from './object.cjs';
    export { named as second, "not-a-name" as quoted } from './other.cjs';
    export { default as text } from './file.txt';
    export { default as json } from './data.json';
    export { default as url } from './icon.png';
    export { default as inline } from './small.png?inline';
    export { own } from './local.js';`,
  'barrel.js': "export * from './index.js';",
  'consumer.js': `import { plain, object, again, first, second, quoted, text, json, url, inline, own } from './barrel.js';
    export const values = { plain, object, again, first, second, quoted, text, json, url, inline, own };`,
  'namespace.js': `import * as all from './barrel.js';
    export const values = { ...all, plain: all.plain, text: all.text };`,
  'lazy.js': "export const values = { ...(await import('./index.js')) };",
};
const expected = {
  plain: 'plain',
  object: { default: 'inner', named: 'object' },
  again: { default: 'inner', named: 'object' },
  first: 'object',
  second: 'other',
  quoted: 'quoted',
  text: 'text',
  json: { a: 1 },
  url: 'icon.png',
  inline: 'data:image/png;base64,cG5n',
  own: 'ownown',
};

describe('the default of a CommonJS module or an asset under another name', () => {
  for (const flags of [
    ['--format=esm'],
    ['--format=esm', '--minify'],
    ['--format=esm', '--splitting'],
    ['--format=esm', '--splitting', '--minify'],
    ['--format=esm', '--preserve-modules'],
    ['--format=cjs', '--platform=node'],
    ['--format=cjs', '--platform=node', '--minify'],
    ['--format=cjs', '--platform=node', '--preserve-modules'],
  ]) {
    for (const entry of ['index', 'barrel', 'consumer', 'namespace', 'lazy']) {
      const esm = flags[0] === '--format=esm';
      // Top-level await only works in ES modules.
      if (entry === 'lazy' && !esm) continue;
      test(`${entry}.js with ${flags.join(' ')}`, async () => {
        const { dir, cleanup } = await createFixture(files);
        try {
          const out = join(dir, 'out');
          mkdirSync(out);
          writeFileSync(
            join(out, 'package.json'),
            JSON.stringify({ type: esm ? 'module' : 'commonjs' }),
          );
          const many = flags.includes('--splitting') || flags.includes('--preserve-modules');
          const args = many ? ['--outdir', out] : ['-o', join(out, `${entry}.js`)];
          const loader = ['--loader:.png=file', '--asset-names=[name]'];
          const built = await runZntc([
            '--bundle',
            join(dir, `${entry}.js`),
            ...flags,
            ...loader,
            ...args,
          ]);
          expect(built.exitCode, built.stderr).toBe(0);
          writeFileSync(
            join(out, 'run.mjs'),
            `const module = await import('./${entry}.js');
             const { values, default: _, 'module.exports': __, __esModule, ...own } = module;
             console.log(JSON.stringify(values ?? own));`,
          );
          const actual = JSON.parse((await runNode(join(out, 'run.mjs'))).stdout);
          expect({ ...actual, url: actual.url.replace('./', '') }).toEqual(expected);
        } finally {
          await cleanup();
        }
      });
    }
  }

  test('one re-export keeps its plain variable', async () => {
    const { dir, cleanup } = await createFixture({
      'plain.cjs': files['plain.cjs'],
      'index.js': "export { default as plain } from './plain.cjs';",
    });
    try {
      const out = join(dir, 'out.mjs');
      await runZntc(['--bundle', join(dir, 'index.js'), '--format=esm', '-o', out]);
      expect(readFileSync(out, 'utf8')).toContain('export { _default as plain };');
    } finally {
      await cleanup();
    }
  });
});
