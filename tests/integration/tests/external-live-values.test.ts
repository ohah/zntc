import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { existsSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runNode, runZntcInDir } from './helpers';

// An imported name is a view of the variable in its module, also when that module is not in the bundle.
describe('values of external packages that change', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  beforeAll(async () => {
    fixture = await createFixture({
      'package.json': '{}',
      'zntc.config.json': '{ "entryErrorGuard": false }',
      'node_modules/live/package.json': '{ "main": "index.js" }',
      'node_modules/live/index.js': `exports.__esModule = true;
        exports.count = 0;
        exports.default = 'first';
        exports.bump = function () { 'use strict'; exports.count++; exports.default = 'second'; return this === undefined; };
        exports['a name'] = 1;`,
      'node_modules/plain/package.json': '{ "main": "index.js" }',
      'node_modules/plain/index.js': 'module.exports = (value) => value * 2;',
      'own-default.js':
        "import kept, { 'a name' as odd } from 'live'; export { kept, odd }; export const twice = () => kept + kept;",
      'use.js':
        "import { bump, count } from 'live'; export const go = () => { bump(); return count; }; export { count as passed };",
    });
  });
  afterAll(() => fixture.cleanup());

  const programs: Record<string, [code: string, shown: string]> = {
    names: [
      "import first, { bump, count, default as again, 'a name' as odd } from 'live'; const before = [count, first, again].join(); const alone = bump(); console.log(before, count, first, again, alone, odd);",
      '0,first,first 1 second second true 1',
    ],
    'names that a function hides': [
      "import { bump, count } from 'live'; import double from 'plain'; const show = (import_Live, live) => ((count) => count)(5) + import_Live + live + count + double(count); bump(); console.log(show(1, 2), { count }.count, typeof count);",
      '11 1 number',
    ],
    'several files': [
      "import { count } from 'live'; import { go, passed } from './use.js'; console.log(count, passed, go(), count, passed);",
      '0 0 1 1 1',
    ],
    'a tag and a call that may be missing': [
      "import { bump, count, nothing } from 'live'; console.log(bump?.(), nothing?.(), bump``, count);",
      'true undefined true 2',
    ],
    'a file that require() loads': [
      "const all = require('./use.js'); const own = require('./own-default.js'); console.log(all.passed, own.kept, all.go(), all.passed, own.kept, own.odd);",
      '0 first 1 1 second 1',
    ],
    'an import below its use': ["console.log(count);\nimport { count } from 'live';", '0'],
  };
  const react = '--platform=react-native';
  const forms = [
    [],
    ['--minify'],
    ['--splitting'],
    ['--preserve-modules'],
    ['--target=es5'],
    ['--dev'],
    [react],
    [react, '--splitting'],
  ];

  test.each(Object.keys(programs))('%s', async (title) => {
    const name = title.replaceAll(' ', '-');
    await Bun.write(join(fixture.dir, `${name}.js`), programs[title][0]);
    for (const form of forms) {
      const out = join(fixture.dir, 'out', name + form.join(''));
      const external = ['--external', 'live', '--external', 'plain'];
      const built = await runZntcInDir(fixture.dir, [
        '--bundle',
        join(fixture.dir, `${name}.js`),
        '--format=cjs',
        '--platform=node',
        ...external,
        ...form,
        '--outdir',
        out,
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      const file = join(out, `${name}.js`);
      const { stdout } = await runNode(existsSync(file) ? file : join(out, 'bundle.js'));
      expect(stdout, form.join(' ')).toBe(programs[title][1]);
    }
  });
});
