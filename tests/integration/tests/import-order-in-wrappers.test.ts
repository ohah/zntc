import { describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

const LOG = 'globalThis.log = [];';
const FILES = {
  'package.json': '{"type":"module"}',
  // Part of a cycle: all.js is still waiting for it.
  'a.js': "import { late } from './all.js'; log.push('a'); export const read = () => late;",
  'b.js': "log.push('b'); export const b = 1; export default 2;",
  'c.js': "log.push('c');",
  'setup.js': "import './c.js';",
  'd.js': "import './a.js'; log.push('d'); export const d = 1;",
  'e.js': "log.push('e'); export const e = 1;",
  'f.cjs': "log.push('f'); exports.f = 1;",
  'g.js': "log.push('g'); export const g = 1; export const unused = 2;",
  'all.js': `import './setup.js'; import { b } from './b.js'; export { e } from './e.js'; import * as ns from './g.js';
    import './f.cjs'; export * from './d.js'; import { read } from './a.js'; export const late = 3;
    log.push('all', b, Object.keys(ns).length, read());`,
  'import.js': `${LOG} import('./all.js').then(() => console.log(log.join()));`,
  'require.js': `${LOG} require('./all.js'); console.log(log.join());`,
};
const ORDER = 'c,b,e,g,f,a,d,all,1,2,3\n';
// An import of names starts its module where the first of them is read.
const REACT_NATIVE_ORDER = 'c,e,g,f,a,d,b,all,1,2,3\n';

const FORMS: Array<[string, string, string[], string?]> = [
  ['import() in one file', 'import.js', ['--format=esm']],
  ['import() in one script', 'import.js', ['--format=iife']],
  ['import() in one CommonJS file', 'import.js', ['--format=cjs']],
  ['import() in ES5', 'import.js', ['--format=iife', '--target=es5']],
  ['import() of a chunk', 'import.js', ['--format=esm', '--splitting']],
  ['require() in one script', 'require.js', ['--format=iife']],
  ['require() in one CommonJS file', 'require.js', ['--format=cjs']],
  ['require() in ES5', 'require.js', ['--format=iife', '--target=es5']],
  ['React Native', 'require.js', ['--platform=react-native'], REACT_NATIVE_ORDER],
];

describe('a module that is loaded later starts its imports in source order', () => {
  test.each(FORMS)('%s', async (_name, entry, args, order = ORDER) => {
    const fixture = await createFixture(FILES);
    try {
      const execute = (file: string) => {
        const child = spawnSync('node', [file], { cwd: fixture.dir, encoding: 'utf8' });
        return child.stderr + child.stdout;
      };
      expect(execute('import.js')).toBe(ORDER);
      for (const minify of [[], ['--minify']]) {
        const out = `out${minify.length}`;
        const output = args.includes('--splitting') ? ['--outdir', out] : ['-o', `${out}/${entry}`];
        const built = await runZntcInDir(fixture.dir, [
          '--bundle',
          entry,
          ...args,
          ...minify,
          ...output,
        ]);
        expect(built.exitCode, built.stderr).toBe(0);
        const type = args.includes('--format=esm') ? 'module' : 'commonjs';
        await Bun.write(join(fixture.dir, out, 'package.json'), `{"type":"${type}"}`);
        expect(execute(`${out}/${entry}`)).toBe(order);
      }
    } finally {
      await fixture.cleanup();
    }
  });
});
