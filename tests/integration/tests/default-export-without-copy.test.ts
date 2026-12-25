import { afterEach, describe, expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

const PRINT = 'console.log(String(value()), value.name);';
// `export default x` exports the value that `x` has when the statement runs.
// [files, does the bundle need a variable for that value?]
const CASES: Record<string, [Record<string, string>, boolean]> = {
  'a function': [
    {
      'entry.js': `import value from './a.js'; ${PRINT}`,
      'a.js': "function add() { return 'add'; } export default add;",
    },
    false,
  ],
  'a function declared behind the export': [
    {
      'entry.js': `import value from './a.js'; ${PRINT}`,
      'a.js': "export default add; function add() { return 'add'; }",
    },
    false,
  ],
  'a constant that the file exports, too': [
    {
      'entry.js': `import value, { add } from './a.js'; ${PRINT} console.log(value === add);`,
      'a.js': "export const add = () => 'add'; export default add;",
    },
    false,
  ],
  'a default that another file passes on': [
    {
      'entry.js': `import { value } from './b.js'; ${PRINT}`,
      'b.js': "export { default as value } from './a.js'; export const value$1 = 1;",
      'a.js': "const value = () => 'value'; export default value;",
    },
    false,
  ],
  'a function that is replaced later': [
    {
      'entry.js': `import value, { swap } from './a.js'; swap(); ${PRINT}`,
      'a.js':
        "function add() { return 'add'; } export default add; export function swap() { add = () => 'other'; }",
    },
    true,
  ],
  'a variable that changes behind the export': [
    {
      'entry.js': "import value from './a.js'; console.log(value);",
      'a.js': 'let count = 1; export default count; count++;',
    },
    true,
  ],
  'a var declared behind the export': [
    {
      'entry.js': "import value from './a.js'; console.log(value);",
      'a.js': 'export default late; var late = 1;',
    },
    true,
  ],
  'a name that eval can assign': [
    {
      'entry.js': "import value, { run } from './a.js'; run('count = 2'); console.log(value);",
      'a.js': 'let count = 1; export default count; export function run(code) { eval(code); }',
    },
    true,
  ],
};

describe('export default of a name', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  for (const [name, [files, copy]] of Object.entries(CASES)) {
    for (const args of [[], ['--format=cjs'], ['--splitting'], ['--target=es5'], ['--minify']]) {
      test(`${name}: ${args.join(' ') || 'esm'}`, async () => {
        const created = await createFixture({ 'package.json': '{"type":"module"}', ...files });
        cleanup = created.cleanup;
        const file = join(
          created.dir,
          'out',
          args[0] === '--format=cjs' ? 'entry.cjs' : 'entry.js',
        );
        const target =
          args[0] === '--splitting' ? ['--outdir', join(created.dir, 'out')] : ['-o', file];
        const source = join(created.dir, 'entry.js');
        const built = await runZntc(['--bundle', source, '--keep-names', ...target, ...args]);
        expect(built.exitCode, built.stderr).toBe(0);
        const native = await runNode(source);
        expect(native.stdout).not.toBe('');
        expect((await runNode(file)).stdout).toBe(native.stdout);
        if (!args.includes('--minify'))
          expect(readFileSync(file, 'utf8').includes('_default')).toBe(copy);
      });
    }
  }
});
