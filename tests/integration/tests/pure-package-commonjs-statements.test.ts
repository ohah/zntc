import { afterEach, describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { createFixture, runZntc } from './helpers';

// Only some statements of a CommonJS module are plain exports that can go when
// nobody imports them. The others have to stay as soon as the module is used,
// also in a package with `"sideEffects": false`, and with them each export
// that the file reads itself. The `validator` package failed so. Node runs the
// sources for the expected output.
const MODULES: Record<string, string> = {
  'babel default': `exports.default = void 0;
function validator() { return 'v'; }
var _default = exports.default = validator;
module.exports = exports.default;
module.exports.default = exports.default;
module.exports.c = 1;`,
  'call at the top': 'const o = {}; exports.c = o; init(); function init() { o.k = 7; }',
  global: 'globalThis.fromModule = 5; exports.c = 1;',
  'reads its export': 'exports.b = 2; exports.c = exports.b + 1;',
  'reads module.exports': 'exports.b = 2; exports.c = module.exports["b"] + 1;',
  'reads this': 'exports.b = 2; exports.c = this.b + 1;',
  'reads an alias': 'exports.b = 2; const all = exports; exports.c = all.b + 1;',
  'passes exports on': 'exports.b = 2; exports.c = Object.keys(exports).length;',
  'reads later': 'exports.b = 2; function get() { return exports.b; } exports.c = get();',
  'calls its export': 'exports.b = () => 3; exports.c = exports.b();',
  'changes its export': 'exports.b = 1; exports.b += 2; exports.b++; exports.c = exports.b;',
  'default value': 'exports.b ||= 3; exports.n ??= 4; exports.c = exports.b + exports.n;',
  'pattern target': '({ b: exports.b } = { b: 6 }); exports.c = exports.b;',
  'changes the value': 'exports.b = []; exports.b.push(1); exports.c = exports.b;',
  'deletes its export': 'exports.b = 2; delete exports.b; exports.c = "b" in exports;',
  'defines its export':
    'Object.defineProperty(exports, "b", { value: 2, enumerable: true }); exports.c = exports.b;',
  'object as a whole': 'module.exports = { b: 2 }; module.exports.c = module.exports.b + 1;',
};
const SHOW = 'JSON.stringify([m.c, m.b, m.default?.name, globalThis.fromModule])';
const ENTRIES: Record<string, string> = {
  'import name':
    "import { c } from 'pkg'; console.log(JSON.stringify([c, globalThis.fromModule]));",
  'import all': `import * as m from 'pkg'; console.log(${SHOW});`,
  'import()': `import('pkg').then((m) => console.log(${SHOW}));`,
  require: `const m = require('pkg'); console.log(${SHOW});`,
  'require a name': "const { c } = require('pkg'); console.log(JSON.stringify([c]));",
};
const EXPECTED: Record<string, string> = {
  'import name':
    "const { c } = require('pkg'); console.log(JSON.stringify([c, globalThis.fromModule]));",
  'import all': ENTRIES.require,
  'import()': ENTRIES.require,
};

describe('statements of a CommonJS module in a package', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  for (const [name, source] of Object.entries(MODULES)) {
    for (const sideEffects of [false, true]) {
      test(`${name}, sideEffects: ${sideEffects}`, async () => {
        const created = await createFixture({
          'node_modules/pkg/package.json': JSON.stringify({
            name: 'pkg',
            main: 'm.js',
            sideEffects,
          }),
          'node_modules/pkg/m.js': source,
        });
        cleanup = created.cleanup;
        for (const [form, entry] of Object.entries(ENTRIES)) {
          const reference = join(created.dir, 'reference.cjs');
          await writeFile(reference, EXPECTED[form] ?? entry);
          const expected = spawnSync('node', [reference], { encoding: 'utf8' });
          expect(expected.status, expected.stderr).toBe(0);
          await writeFile(join(created.dir, 'index.js'), entry);
          const out = join(created.dir, 'out.cjs');
          const built = await runZntc([
            '--bundle',
            join(created.dir, 'index.js'),
            '--format=cjs',
            '-o',
            out,
          ]);
          expect(built.exitCode, built.stderr).toBe(0);
          const run = spawnSync('node', [out], { encoding: 'utf8' });
          expect(run.stdout + run.stderr, form).toBe(expected.stdout);
        }
      });
    }
  }

  test('an export that nobody reads still goes', async () => {
    const created = await createFixture({
      'node_modules/pkg/package.json': '{"name":"pkg","main":"m.js","sideEffects":false}',
      'node_modules/pkg/m.js':
        "exports.a = exports.b = void 0; exports.a = 'gone'; exports.b = 'kept'; exports.x = 'gone too';",
      'index.js': "import { b } from 'pkg'; console.log(b);",
    });
    cleanup = created.cleanup;
    const built = await runZntc(['--bundle', join(created.dir, 'index.js'), '--format=esm']);
    expect(built.stdout).toContain('kept');
    expect(built.stdout).not.toContain('gone');
  });
});
