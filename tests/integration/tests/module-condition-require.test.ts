import { describe, test, expect } from 'bun:test';
import { bundleAndRun } from './helpers';

// `import` and `require()` of one package met different conditions, so the bundle had the package twice, with
// two states. "module" is there for bundlers, to get one file for both.

const pack = (conditions: Record<string, string>) =>
  JSON.stringify({ name: 'lib', version: '1.0.0', exports: { '.': conditions } });
const state =
  "let count = 0; export const add = () => ++count; export default function lib() { return 'module'; }";
const files = (conditions: Record<string, string>, extra: Record<string, string>) => ({
  'node_modules/lib/package.json': pack(conditions),
  'node_modules/lib/module.mjs': state,
  'node_modules/lib/import.mjs': state.replace("'module'", "'import'"),
  'node_modules/lib/require.cjs':
    "let count = 0; module.exports = () => 'require'; module.exports.add = () => ++count;",
  'node_modules/lib/node.cjs': "module.exports = () => 'node'; module.exports.add = () => 1;",
  ...extra,
});
const both = {
  'main.js':
    "import lib, { add } from 'lib'; import { more } from './more.cjs'; add(); console.log(lib(), more(), add());",
  'more.cjs':
    "const lib = require('lib'); exports.more = () => { lib.add(); return typeof lib.default === 'function' ? lib.default() : lib(); };",
};
const run = async (sources: Record<string, string>, args: string[]) => {
  const { runOutput, exitCode, cleanup } = await bundleAndRun(sources, 'main.js', args);
  try {
    expect(exitCode).toBe(0);
    return runOutput.trim();
  } finally {
    await cleanup();
  }
};

describe('"module" for require()', () => {
  const dual = { module: './module.mjs', import: './import.mjs', require: './require.cjs' };
  for (const platform of ['browser', 'neutral'])
    for (const minify of [[], ['--minify']]) {
      test(`one copy for import and require: ${platform} ${minify}`, async () => {
        expect(await run(files(dual, both), [`--platform=${platform}`, ...minify])).toBe(
          'module module 3',
        );
      });
    }

  test('platform node keeps the CommonJS file', async () => {
    const conditions = { node: './node.cjs', ...dual };
    expect(
      await run(files(conditions, { 'main.js': "console.log(require('lib')());" }), [
        '--platform=node',
      ]),
    ).toBe('node');
    expect(
      await run(files(dual, { 'main.js': "console.log(require('lib')());" }), ['--platform=node']),
    ).toBe('require');
  });

  test('the order in the package decides', async () => {
    const conditions = { require: './require.cjs', module: './module.mjs' };
    expect(
      await run(files(conditions, { 'main.js': "console.log(require('lib')());" }), [
        '--platform=browser',
      ]),
    ).toBe('require');
  });

  test('a required default export is at .default', async () => {
    const main =
      "const lib = require('lib'); console.log(typeof lib, lib.default(), lib.__esModule, Object.keys(lib).join());";
    expect(await run(files(dual, { 'main.js': main }), ['--platform=browser'])).toBe(
      'object module true add,default',
    );
  });
});
