import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

// Each module exports the function `f`, which runs after the module was evaluated.
const MODULES: Record<string, string> = {
  named:
    "import { named } from 'ext'; export const v = named; export function f() { return named; }",
  default:
    "import D from 'ext'; export const v = typeof D; export function f() { return typeof D; }",
  namespace:
    "import * as N from 'ext'; export const v = N.named; export function f() { return N.named + ('missing' in N); }",
  several:
    "import D, { named as n } from 'ext'; import E, * as N from 'ext'; export const v = typeof D + n; export const f = () => typeof E + n + N.named;",
  reexport:
    "export { named as v, 'a-b' as w, default } from 'ext'; import { fn } from 'ext'; export function f() { return fn(); }",
  imported:
    "import { named, fn as g } from 'ext'; export { named as v, g }; export function f() { return g(); }",
  'imported default': "import D from 'ext'; export { D }; export const f = () => typeof D;",
  'imported namespace':
    "import * as N from 'ext'; export { N as v }; export const f = () => N.named;",
  star: "export * from 'ext'; export const v = 1; export const f = () => 1; export const fn = 'mine';",
  'star as': "export * as v from 'ext'; export const f = () => 1;",
  builtin:
    "import { join } from 'node:path'; import * as os from 'node:os'; export const v = join('a', 'b'); export function f() { return join('c', 'd') + typeof os.type(); }",
  'side effect': "import 'ext'; export const v = globalThis.loaded; export const f = () => 1;",
  shadowed:
    "import { named } from 'ext'; export function f(named) { return (() => named)() ?? 'argument'; } export const v = (() => { const x = named; return x; })();",
  'names of other modules':
    "import { named } from 'ext'; import { value } from './names.mjs'; export const v = named + value; export function f() { return named + value; }",
};

const SHOW = `(m) => {
  const out = {};
  const show = (value) => typeof value === 'function' ? 'function' : value && typeof value === 'object' ? list(value) : value;
  const list = (from) => Object.keys(from).filter((key) => key !== '__esModule' && key !== 'module.exports').sort().map((key) => [key, from[key]].map(show).join());
  for (const key of Object.keys(m).sort()) {
    if (key !== '__esModule' && key !== 'module.exports') out[key] = key === 'f' || key === 'g' ? String(m[key]()) : show(m[key]);
  }
  console.log(JSON.stringify(out));
}`;

describe('an ES module that is loaded on demand reads external modules', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  // CommonJS output loads the package with require(), so it has to be a CommonJS package there.
  const files: Record<string, string> = {
    'esm/node_modules/ext/package.json': '{"name":"ext","type":"module","exports":"./index.js"}',
    'esm/node_modules/ext/index.js':
      "globalThis.loaded = 'loaded'; export const named = 'named'; export function fn() { return 'fn'; } export default fn; const ab = 'ab'; export { ab as 'a-b' };",
    'cjs/node_modules/ext/package.json': '{"name":"ext"}',
    'cjs/node_modules/ext/index.js':
      "globalThis.loaded = 'loaded'; exports.named = 'named'; exports.fn = function () { return 'fn'; }; exports['a-b'] = 'ab';",
  };
  const names = Object.keys(MODULES);
  for (const format of ['esm', 'cjs']) {
    files[`${format}/reexports.mjs`] = "export { named as v, fn as g } from 'ext';";
    files[`${format}/names.mjs`] =
      "import { fn as named } from 'ext'; const import_Ext = 1; export const value = named() + import_Ext;";
    // With these the wrapped files do not meet in a bundle of their own.
    files[`${format}/names.cjs`] = "module.exports = require('./names.mjs');";
    names.forEach((name, index) => {
      files[`${format}/m${index}.mjs`] = MODULES[name]!;
      files[`${format}/require${index}.cjs`] =
        `require('./names.cjs'); require('./reexports.mjs'); (${SHOW})(require('./m${index}.mjs'));`;
      files[`${format}/import${index}.mjs`] = `import('./m${index}.mjs').then(${SHOW});`;
    });
  }
  beforeAll(async () => {
    fixture = await createFixture(files);
  });
  afterAll(() => fixture.cleanup());

  const run = (cwd: string, file: string) => {
    const child = spawnSync('node', [file], { cwd, encoding: 'utf8' });
    return child.stderr + child.stdout;
  };

  describe.each(['require', 'import'])('by %s()', (how) => {
    test.each(names)('%s', async (name) => {
      const base = `${how}${names.indexOf(name)}`;
      const source = `${base}.${how === 'import' ? 'mjs' : 'cjs'}`;
      for (const [format, extension] of [
        ['esm', 'mjs'],
        ['cjs', 'cjs'],
      ]) {
        // `export *` also passes the name `module.exports` on, and require() in Node returns just that.
        if (how === 'require' && name === 'star' && format === 'cjs') continue;
        const cwd = join(fixture.dir, format!);
        const expected = run(cwd, source);
        expect(expected).toMatch(/^\{.*\}\n$/);
        for (const options of [[], ['--minify'], ['--target=es5'], ['--splitting']]) {
          const splits = options[0] === '--splitting';
          const output = splits ? `split/${base}.${extension}` : `out-${base}.${extension}`;
          const built = await runZntcInDir(cwd, [
            '--bundle',
            source,
            '--platform=node',
            `--format=${format}`,
            '--external',
            'ext',
            ...options,
            ...(splits
              ? ['--outdir', 'split', `--out-extension:.js=.${extension}`]
              : ['-o', output]),
          ]);
          expect(built.exitCode, built.stderr).toBe(0);
          expect(run(cwd, output), `${format} ${options}`).toBe(expected);
        }
      }
    });
  });

  test('the parameters of an IIFE with globals', async () => {
    const output = 'out-global.js';
    const built = await runZntcInDir(join(fixture.dir, 'esm'), [
      '--bundle',
      `import${names.indexOf('several')}.mjs`,
      '--format=iife',
      '--external',
      'ext',
      '--globals=ext=External',
      '-o',
      output,
    ]);
    expect(built.exitCode, built.stderr).toBe(0);
    const child = spawnSync(
      'node',
      ['-e', `globalThis.External = { named: 'named' }; require('./${output}');`],
      { cwd: join(fixture.dir, 'esm'), encoding: 'utf8' },
    );
    expect(child.stderr + child.stdout).toBe('{"f":"objectnamednamed","v":"objectnamed"}\n');
  });

  test('the automatic JSX runtime', async () => {
    const jsx = await createFixture({
      'node_modules/react/package.json':
        '{"name":"react","exports":{"./jsx-runtime":"./jsx-runtime.js"}}',
      'node_modules/react/jsx-runtime.js': "exports.jsx = (type) => '<' + type + '>';",
      'view.jsx': 'export const v = <a />; export function f() { return <b />; }',
      'entry.mjs': "import('./view.jsx').then((m) => console.log(m.v + m.f()));",
    });
    try {
      const built = await runZntcInDir(jsx.dir, [
        '--bundle',
        'entry.mjs',
        '--platform=node',
        '--format=esm',
        '--jsx=automatic',
        '--external',
        'react/jsx-runtime',
        '-o',
        'out.mjs',
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      const child = spawnSync('node', ['out.mjs'], { cwd: jsx.dir, encoding: 'utf8' });
      expect(child.stderr + child.stdout).toBe('<a><b>\n');
    } finally {
      await jsx.cleanup();
    }
  });
});
