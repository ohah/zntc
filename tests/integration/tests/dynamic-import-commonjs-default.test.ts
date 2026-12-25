import { expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// As with a static import: where Node reads the importing file as an ES module, the default is
// `module.exports`. Other files follow Babel and get `exports.default`.
for (const [file, type, expected] of [
  ['main.mjs', '', 'object'],
  ['main.js', '"type":"module"', 'object'],
  ['main.js', '', 'inner'],
] as const) {
  for (const flags of [[], ['--splitting'], ['--splitting', '--minify']]) {
    const name = `${file} {${type}} ${flags.join(' ')}`;
    test(`the default of import() of a CommonJS file with __esModule: ${name}`, async () => {
      const { dir, cleanup } = await createFixture({
        'package.json': `{${type}}`,
        'lib/package.json': '{"type":"commonjs"}',
        'lib/value.js':
          "Object.defineProperty(exports, '__esModule', { value: true }); exports.default = 'inner'; exports.named = 1;",
        [file]: `import('./lib/value.js').then((m) => {
          console.log(typeof m.default === 'object' ? 'object' : m.default, m.named);
        });`,
        'out/package.json': '{"type":"module"}',
      });
      try {
        const out = flags.length
          ? ['--outdir', join(dir, 'out')]
          : ['-o', join(dir, 'out/main.js')];
        const args = ['--bundle', join(dir, file), '--format=esm', ...flags, ...out];
        const built = await runZntc(args);
        expect(built.exitCode, built.stderr).toBe(0);
        expect((await runNode(join(dir, 'out/main.js'))).stdout).toBe(`${expected} 1`);
      } finally {
        await cleanup();
      }
    });
  }
}
