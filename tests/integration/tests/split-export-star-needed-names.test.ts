import { afterEach, describe, expect, test } from 'bun:test';
import { buildAndRunEntries, createFixture, OUTPUT_LAYOUTS } from './helpers';

// A file behind `export * from` was written as a whole when the output has several files,
// but the imports that only its unneeded statements use were dropped. @reduxjs/toolkit
// stopped so with "weakMapMemoize is not defined".
const PURE = '{"type":"module","sideEffects":false,"main":"index.js"}';
const PACKAGES = {
  'package.json': '{"type":"module"}',
  'node_modules/memo/package.json': PURE,
  'node_modules/memo/index.js': 'export const memo = (create) => create; export const other = 1;',
  'node_modules/kit/package.json': PURE,
  'node_modules/kit/index.js': `import { memo } from 'memo';
const creator = (memoize) => memoize(() => 'draft');
const draft = /* @__PURE__ */ creator(memo);
const configure = () => 'configure';
const later = () => 'later';
export { configure, draft, later };`,
  'node_modules/kit-react/package.json': PURE,
  'node_modules/kit-react/index.js': "export * from 'kit'; export const own = 'own';",
  // This package does not say that its files are free of side effects.
  'node_modules/effects/package.json': '{"type":"module","main":"index.js"}',
  'node_modules/effects/index.js': `const log = (globalThis.log ??= []);
log.push(1);
export const unneeded = log.push(2);
export const needed = 'needed';
log.push(3);`,
  'node_modules/effects-all/package.json': '{"type":"module","main":"index.js"}',
  'node_modules/effects-all/index.js': "export * from 'effects';",
  'index.js': `import { configure } from 'kit-react';
import { needed } from 'effects-all';
console.log(configure(), needed, globalThis.log.join());
import('./page.js').then((page) => page.show());`,
};
const CASES: [string, Record<string, string>, string][] = [
  [
    'a name that only another chunk reads',
    {
      'page.js':
        "import { later } from 'kit-react'; export const show = () => console.log(later());",
    },
    'later',
  ],
  [
    'import() of the file with the star',
    {
      'page.js': `export const show = async () => {
  const kit = await import('kit-react');
  // Node adds two names to a CommonJS file.
  const names = Object.keys(kit).filter((name) => !['default', 'module.exports'].includes(name));
  console.log(names.sort().join(), kit['dra' + 'ft']());
};`,
    },
    'configure,draft,later,own draft',
  ],
  [
    'a namespace that is passed on',
    {
      'page.js': `import * as kit from 'kit-react';
const read = (object, name) => object[name];
export const show = () => console.log(Object.keys(kit).sort().join(), read(kit, 'draft')());`,
    },
    'configure,draft,later,own draft',
  ],
];

describe('files behind export * in an output of several files', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  for (const [name, files, expected] of CASES) {
    for (const layout of OUTPUT_LAYOUTS) {
      for (const args of [[], ['--minify']]) {
        test(`${name}: ${[...layout, ...args].join(' ')}`, async () => {
          const created = await createFixture({ ...PACKAGES, ...files });
          cleanup = created.cleanup;
          const [index] = await buildAndRunEntries(created.dir, ['index.js'], layout, args);
          expect(index.trim()).toBe(`configure needed 1,2,3\n${expected}`);
        });
      }
    }
  }
});
