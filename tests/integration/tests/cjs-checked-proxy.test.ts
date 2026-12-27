import { test, expect } from 'bun:test';
import { join } from 'node:path';
import { build } from '@zntc/core';
import { createFixture, runNode } from './helpers';

for (const [scenario, check, after, output] of [
  ['an independent check', "console.log('check')", '', 'check\nimpl\nused'],
  [
    'a reader after the block',
    "console.log('check')",
    'console.log(module.exports.extra());',
    'check\nimpl\nEXTRA\nused',
  ],
  [
    'an escaped module',
    'globalThis.saved = module',
    'console.log(globalThis.saved.exports.extra());',
    'impl\nEXTRA\nused',
  ],
  ['a second require', "console.log(require('./impl.cjs').extra())", '', 'impl\nEXTRA\nused'],
] as const) {
  test(`forwarding CommonJS names after ${scenario}`, async () => {
    const fixture = await createFixture({
      'm.js': "import { used } from './lib.cjs'; console.log(used());",
      'lib.cjs': `'use strict';
        function check() { ${check}; }
        if (process.env.NODE_ENV === 'production') {
          check();
          module.exports = require('./impl.cjs');
        } else { module.exports = require('./dev.cjs'); }
        ${after}`,
      'impl.cjs':
        "console.log('impl'); exports.used = () => 'used'; exports.extra = () => 'EXTRA';",
      'dev.cjs': "throw Error('development branch');",
    });
    try {
      const result = await build({
        entryPoints: [join(fixture.dir, 'm.js')],
        minify: true,
        platform: 'browser',
        format: 'esm',
        define: { 'process.env.NODE_ENV': '"production"' },
        write: false,
      });
      expect(result.errors).toEqual([]);
      const code = result.outputFiles![0]!.text;
      expect(code.includes('EXTRA')).toBe(output.includes('EXTRA'));
      const file = join(fixture.dir, 'bundle.mjs');
      await Bun.write(file, code);
      expect((await runNode(file)).stdout.trim()).toBe(output);
    } finally {
      await fixture.cleanup();
    }
  });
}
