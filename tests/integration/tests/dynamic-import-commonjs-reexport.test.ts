import { describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

const named = `export { a } from './parts.cjs'; export { default as whole } from './whole.cjs';`;
const barrels: Record<string, Record<string, string>> = {
  direct: { 'barrel.js': named },
  star: {
    'barrel.js': `export * from './parts.cjs'; export { default as whole } from './whole.cjs';`,
  },
  'star of a barrel': { 'barrel.js': `export * from './inner.js';`, 'inner.js': named },
  'names of a barrel': { 'barrel.js': `export { a, whole } from './inner.js';`, 'inner.js': named },
};

test('import() of a CommonJS module that is also imported by name', async () => {
  const { dir, cleanup } = await createFixture({
    'package.json': '{"type":"module"}',
    'parts.cjs': 'exports.a = 1; exports.b = 2;',
    'main.js': `import { a } from './parts.cjs';
      const all = await import('./parts.cjs');
      console.log(a, all.b, all.default.b);`,
  });
  try {
    const out = join(dir, 'out/main.js');
    const built = await runZntc(['--bundle', join(dir, 'main.js'), '--format=esm', '-o', out]);
    expect(built.exitCode, built.stderr).toBe(0);
    expect((await runNode(out)).stdout).toBe('1 2 2');
  } finally {
    await cleanup();
  }
});

test('import() of a CommonJS package without side effects', async () => {
  const { dir, cleanup } = await createFixture({
    'package.json': '{"type":"module"}',
    'node_modules/pkg/package.json': '{"main":"index.js","sideEffects":false}',
    'node_modules/pkg/index.js':
      "if (process.env.NODE_ENV === 'production') { module.exports = require('./lib/all.js'); } else { module.exports = require('./lib/all.js'); }",
    'node_modules/pkg/lib/all.js': 'exports.a = 1; exports.b = () => 2;',
    'main.js': "const all = await import('pkg'); console.log(all.a, all.b(), all.default.a);",
  });
  try {
    const out = join(dir, 'out/main.js');
    const built = await runZntc(['--bundle', join(dir, 'main.js'), '--format=esm', '-o', out]);
    expect(built.exitCode, built.stderr).toBe(0);
    expect((await runNode(out)).stdout).toBe('1 2 1');
  } finally {
    await cleanup();
  }
});

describe('import() of a barrel over CommonJS modules', () => {
  for (const [name, files] of Object.entries(barrels)) {
    for (const flags of [[], ['--minify']]) {
      test([name, ...flags].join(' '), async () => {
        const { dir, cleanup } = await createFixture({
          'package.json': '{"type":"module"}',
          'parts.cjs': 'exports.a = 1; exports.b = 2;',
          'whole.cjs': 'module.exports = function whole() { return "whole"; };',
          'main.js': `const all = { ...(await import('./barrel.js')) };
            console.log(all.a, all.whole());`,
          ...files,
        });
        try {
          const out = join(dir, 'out/main.js');
          const args = ['--bundle', join(dir, 'main.js'), '--format=esm', '-o', out];
          const built = await runZntc([...args, ...flags]);
          expect(built.exitCode, built.stderr).toBe(0);
          expect((await runNode(out)).stdout).toBe('1 whole');
        } finally {
          await cleanup();
        }
      });
    }
  }
});
