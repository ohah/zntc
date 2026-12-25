import { afterEach, describe, expect, test } from 'bun:test';
import { buildAndRunEntries, createFixture, OUTPUT_LAYOUTS } from './helpers';

// `anim` marks only its index as a file with side effects. `import()` and
// `require()` of a package that passes everything of it on lost the files behind
// the index: `d3` had no `active`.
const pkg = (name: string) =>
  JSON.stringify({ name, main: 'index.js', type: 'module', sideEffects: ['index.js'] });
const FILES = {
  'package.json': '{"type":"module"}',
  'node_modules/anim/package.json': pkg('anim'),
  'node_modules/anim/index.js':
    "export { default as active } from './active.js'; export { default as interrupt } from './interrupt.js';",
  'node_modules/anim/active.js': "export default function () { return 'active'; }",
  'node_modules/anim/interrupt.js':
    "export default function interrupt(value = 'interrupt') { return value; }",
  'node_modules/zoom/package.json': pkg('zoom'),
  'node_modules/zoom/index.js':
    "import { interrupt } from 'anim'; export function zoom() { return 'zoom ' + interrupt(); }",
  'node_modules/all/package.json': pkg('all'),
  'node_modules/all/index.js': "export * from 'zoom'; export * from 'anim';",
  'static.js': "import * as m from 'all'; show(m);",
  'dynamic.js': "import('all').then(show);",
  'required.cjs': "show(require('all'));",
};
const SHOW =
  "function show(m) { console.log(Object.keys(m).filter((k) => typeof m[k] === 'function').sort().map((k) => k + ':' + m[k]()).join()); }\n";

describe('re-exports of a package that is loaded as a whole', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  for (const layout of OUTPUT_LAYOUTS) {
    for (const entry of ['static.js', 'dynamic.js', 'required.cjs']) {
      test(`${layout.join(' ')} ${entry}`, async () => {
        const created = await createFixture({ ...FILES, [entry]: SHOW + FILES[entry] });
        cleanup = created.cleanup;
        const [output] = await buildAndRunEntries(created.dir, [entry], layout);
        expect(output.trim()).toBe('active:active,interrupt:interrupt,zoom:zoom interrupt');
      });
    }
  }
});
