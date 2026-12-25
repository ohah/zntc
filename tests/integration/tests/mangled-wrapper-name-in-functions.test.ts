import { afterEach, describe, expect, test } from 'bun:test';
import { buildAndRunEntries, createFixture, OUTPUT_LAYOUTS } from './helpers';

// `require('./ms.cjs')` inside a function becomes a call of the wrapper of that
// module. The short name of the wrapper has to stay visible there: a nested
// function with the same name took the call. The `debug` package failed so.
const FILES = {
  'ms.cjs': "exports.tag = () => 'ms';",
  'used.cjs': 'exports.used = 1;',
  'lib.cjs': `module.exports = function setup() {
  api.humanize = require('./ms.cjs').tag;
  function api() { return [one(), two(), three(), four()]; }
  function one() { return 1; }
  function two() { return 2; }
  function three() { return 3; }
  function four() { return 4; }
  function five() { return api(); }
  function six() { return five(); }
  function seven() { return six(); }
  function eight() { return seven(); }
  api.eight = eight;
  return api;
};`,
  'index.js': `import setup from './lib.cjs';
import used from './used.cjs';
const api = setup();
console.log(api.humanize(), api.eight().join(), used.used);`,
  'other.js': "import ms from './ms.cjs'; console.log(ms.tag());",
};

describe('the short name of a CommonJS wrapper inside functions', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  for (const layout of OUTPUT_LAYOUTS) {
    for (const flag of ['--minify', '--minify-identifiers']) {
      test(`${layout.join(' ')} ${flag}`, async () => {
        const created = await createFixture(FILES);
        cleanup = created.cleanup;
        const entries = layout[0] === 'splitting' ? ['index.js', 'other.js'] : ['index.js'];
        const [index] = await buildAndRunEntries(created.dir, entries, layout, [flag]);
        expect(index.trim()).toBe('ms 1,2,3,4 1');
      });
    }
  }
});
