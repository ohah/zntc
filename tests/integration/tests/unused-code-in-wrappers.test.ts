// A wrapped module loses the statements and imports that nobody reads, like every other module.
// What it does when it is loaded stays, and so does everything that a reader of the whole module sees.
import { describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

const LIBRARY = {
  'node_modules/lib/package.json': '{"name":"lib","main":"index.js","type":"module"}',
  'node_modules/lib/index.js': `import { check, helper } from 'quiet'; import './effect.js'; import table from './table.cjs';
    import { unread } from './counted.cjs'; import * as whole from './whole.js'; import Shape from './shape.js';
    const value = 'GONE_VALUE'; function dead() { return helper() + value; }
    let count = 0; const up = () => ++count; up(); const kept = log.push('index') > 0; let late; late = [table.k, kept];
    if (__DEV__) check();
    export function read() { return [count, late, new Shape().area(), Object.keys(whole).join()]; }
    export { again as passed } from './whole.js'; export let written; export const write = (v) => { written = v; };
    export default function () { return 'default'; }`,
  'node_modules/lib/effect.js': "log.push('effect'); const quiet = 'GONE_QUIET';",
  'node_modules/lib/table.cjs': "log.push('table'); exports.k = 'table';",
  'node_modules/lib/counted.cjs': "log.push('counted'); exports.unread = 1;",
  'node_modules/lib/whole.js': 'export const one = 1; export const again = () => one + 1;',
  'node_modules/lib/shape.js': `function Shape() {} Shape.prototype.area = function () { return 'area'; };
    export default Shape; export const other = 'GONE_OTHER';`,
  // A package whose files can be left out.
  'node_modules/quiet/package.json':
    '{"name":"quiet","main":"index.js","type":"module","sideEffects":false}',
  'node_modules/quiet/index.js':
    "export { check } from './check.js'; export { helper } from './helper.js';",
  'node_modules/quiet/check.js':
    "import { big } from './big.cjs'; export function check() { return 'GONE_CHECK' + big; }",
  'node_modules/quiet/big.cjs': "exports.big = 'GONE_BIG';",
  'node_modules/quiet/helper.js': "export const helper = () => 'GONE_HELPER';",
  'log.cjs': 'Object.assign(globalThis, { log: [], __DEV__: false });',
  'show.cjs': `module.exports = (lib) => { lib.write(5);
    console.log(JSON.stringify([Object.keys(lib).filter((k) => k !== '__esModule' && k !== 'module.exports').sort(), lib.read(), lib.passed(), lib.written, lib.default(), log])); };`,
};
const ENTRIES = {
  'require()': "require('./log.cjs'); require('./show.cjs')(require('lib'));",
  'import()': "require('./log.cjs'); import('lib').then(require('./show.cjs'));",
};

const FORMS: Array<[string, string[]]> = [
  ['CommonJS', ['--format=cjs', '--platform=node']],
  ['minified', ['--format=cjs', '--platform=node', '--minify']],
  ['function', ['--format=iife', '--platform=browser']],
  ['ES5', ['--format=iife', '--platform=browser', '--target=es5']],
  ['React Native', ['--platform=react-native']],
  ['React Native, minified', ['--platform=react-native', '--minify']],
];

describe.each(Object.entries(ENTRIES))('a module behind %s', (_name, entry) => {
  test.each(FORMS)('%s', async (form, args) => {
    const fixture = await createFixture({ ...LIBRARY, 'entry.cjs': entry });
    try {
      const execute = (file: string) => {
        const child = spawnSync('node', [file], { cwd: fixture.dir, encoding: 'utf8' });
        return child.stderr + child.stdout;
      };
      const built = await runZntcInDir(fixture.dir, [
        '--bundle',
        'entry.cjs',
        ...args,
        '--define:__DEV__=false',
        '--minify-syntax',
        '-o',
        'out.cjs',
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      // React Native starts a file when its first name is read, so the order is its own.
      const comparable = (text: string) =>
        form.startsWith('React') ? text.replace(/\["effect".*$/m, '') : text;
      const expected = execute('entry.cjs');
      expect(expected).toContain('["effect","table","counted","index"]');
      expect(comparable(execute('out.cjs'))).toBe(comparable(expected));
      expect(await Bun.file(join(fixture.dir, 'out.cjs')).text()).not.toContain('GONE');
    } finally {
      await fixture.cleanup();
    }
  });
});
