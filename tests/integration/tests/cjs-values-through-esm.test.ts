import { afterEach, describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { createFixture, runZntcInDir } from './helpers';

/** Defaults and names of CommonJS modules that arrive through an ES module. */
const barrels: Record<string, string> = {
  'an import that is exported': "import X from './f.cjs';\nexport { X };",
  'a re-exported default': "export { default as X } from './f.cjs';",
  'default and names':
    "import X, { named } from './f.cjs';\nexport { X, named };\nexport const own = 'own';",
  'the same value twice': "import X from './f.cjs';\nexport { X };\nexport default X;",
  'an export star': "export * from './inner.js';",
  'an object with a default':
    "export { default as X } from './o.cjs';\nexport { named } from './o.cjs';",
};
const shared = {
  'package.json': '{"type":"module"}',
  'f.cjs': "module.exports = function make(v) { this.v = v; };\nmodule.exports.named = 'n';\n",
  'o.cjs': "exports.default = 5;\nexports.named = 'n';\nexports.other = 'o';\n",
  'inner.js': "import X from './f.cjs';\nexport { X };\n",
  // Node lists `module.exports` next to the names of a CommonJS file.
  'show.js':
    "export const show = (m) => Object.keys(m).sort().map((k) => k + ':' + (typeof m[k] === 'object' ? Object.keys(m[k]).filter((n) => n !== 'module.exports') : typeof m[k]));\n",
};
const uses: Record<string, string> = {
  'the namespace': "import * as ns from './barrel.js';\nconsole.log(show(ns).join());",
  'a member': "import * as ns from './barrel.js';\nconsole.log(typeof ns.X);",
  'a constructor':
    "import * as ns from './barrel.js';\nconsole.log(typeof ns.X === 'function' ? new ns.X(3).v + new ns.X(4).v : 0);",
  'a named import': "import { X } from './barrel.js';\nconsole.log(typeof X, show({ X }).join());",
  'import()': "import('./barrel.js').then((ns) => console.log(show(ns).join()));",
};
const outputs = {
  esm: ['--format=esm', '-o', 'out.mjs'],
  'cjs, minified': ['--format=cjs', '--minify', '-o', 'out.cjs'],
  'esm, ES5': ['--format=esm', '--target=es5', '-o', 'out.mjs'],
};

describe('CommonJS values that pass through an ES module', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  test.each(Object.entries(barrels))('%s', async (_, barrel) => {
    for (const [use, code] of Object.entries(uses)) {
      const fixture = await createFixture({
        ...shared,
        'barrel.js': barrel,
        'entry.js': `import { show } from './show.js';\n${code}\n`,
      });
      cleanup = fixture.cleanup;
      const node = (file: string) => {
        const run = spawnSync('node', [file], { cwd: fixture.dir, encoding: 'utf8' });
        return run.stderr + run.stdout;
      };
      const expected = node('entry.js');
      expect(expected).not.toContain('Error');
      for (const [name, args] of Object.entries(outputs)) {
        const bundle = ['--bundle', 'entry.js', '--platform=node', ...args];
        const result = await runZntcInDir(fixture.dir, bundle);
        expect(result.exitCode, result.stderr).toBe(0);
        expect([use, name, node(args.at(-1)!)]).toEqual([use, name, expected]);
      }
      await cleanup();
      cleanup = undefined;
    }
  });
});
