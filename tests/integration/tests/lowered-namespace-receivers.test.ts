import { afterEach, describe, expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// `ns.f(...args)` is `ns.f.apply(ns, args)` in old syntax. That must not bring all exports of the
// file along, and a function that reads its `this` still has to get it.
const FILES = {
  'package.json': '{"type":"module"}',
  'lib.js': `import * as inner from './part.js';
    export * from './part.js'; export * as texts from './texts.js'; export { inner };`,
  'part.js': `export const join = (...list) => list.join('-'); export const none = undefined;
    export const unused = 'UNUSED';`,
  'texts.js': "export const text = 'TEXTS';",
  'common.cjs':
    'exports.name = "common"; exports.read = function (...l) { return this.name + l; };',
  'own.js': "export const name = 'own'; export function read(...l) { return this.name + l; }",
};
const CASES: Record<string, { entry: string; whole?: boolean }> = {
  'a spread': { entry: "import * as lib from './lib.js'; console.log(lib.join(...[1, 2]));" },
  'rest parameters': {
    entry:
      "import * as lib from './lib.js'; const f = (...a) => lib.join(...a, 3); console.log(f(1));",
  },
  'in an async function': {
    entry:
      "import * as lib from './lib.js'; const f = async (...a) => lib.join(...a, await 3); f(1).then(console.log);",
  },
  'with a pause in the arguments': {
    entry:
      "import * as lib from './lib.js'; const f = async (x) => lib.join(x, await 3); f(1).then(console.log);",
  },
  'a pause in a generator': {
    entry:
      "import * as lib from './lib.js'; function* f() { return lib.join(1, yield 2, lib.join(yield 3)); } const i = f(); i.next(); i.next('a'); console.log(i.next('b').value);",
  },
  'a named namespace and a pause': {
    entry:
      "import { inner } from './lib.js'; const f = async (x) => inner.join(x, await 3); f(1).then(console.log);",
    whole: true,
  },
  'the test of an optional chain': {
    entry: "import * as lib from './lib.js'; console.log(lib?.join(...[1, 2]), lib?.texts.text);",
    whole: true,
  },
  'an optional call': {
    entry: "import * as lib from './lib.js'; console.log(lib.join?.(1, 2), lib.none?.(3));",
  },
  'an optional call with a spread': {
    entry: "import * as lib from './lib.js'; console.log(lib.join?.(...[1, 2]));",
  },
  'a namespace that another file exports': {
    entry: "import { inner } from './lib.js'; console.log(inner.join(...[1, 2]));",
  },
  'a call that names the object itself': {
    entry: "import * as own from './own.js'; console.log(own.read.apply(own, [1]));",
    whole: true,
  },
  'a function that reads its "this"': {
    entry: "import * as own from './own.js'; console.log(own.read(...[1, 2]));",
    whole: true,
  },
  'an optional call of a function that reads its "this"': {
    entry: "import * as own from './own.js'; console.log(own.read?.(1), own.read?.(...[2]));",
    whole: true,
  },
  'a pause before a function that reads its "this"': {
    entry:
      "import * as own from './own.js'; const f = async (x) => own.read(x, await 3); f(1).then(console.log);",
    whole: true,
  },
  'a CommonJS module': {
    entry: "import * as common from './common.cjs'; console.log(common.read(...[1], 2));",
    whole: true,
  },
  'the object is used, too': {
    entry:
      "import * as lib from './lib.js'; console.log(lib.join(...[1, 2]), Object.keys(lib).join());",
    whole: true,
  },
};

describe('a namespace that a lowered call would pass on', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  for (const [name, { entry, whole }] of Object.entries(CASES)) {
    test(name, async () => {
      const created = await createFixture({ ...FILES, 'entry.js': entry });
      cleanup = created.cleanup;
      const source = join(created.dir, 'entry.js');
      const native = await runNode(source);
      expect(native.stderr).toBe('');
      for (const target of ['es2020', 'es2015', 'es5'])
        for (const flags of [
          ['--format=esm'],
          ['--format=esm', '--minify'],
          ['--format=esm', '--splitting'],
          ['--format=cjs'],
        ]) {
          const label = [target, ...flags].join(' ');
          const out = join(created.dir, target + flags.length + (flags[1] ?? ''));
          const file = join(out, flags[0] === '--format=cjs' ? 'entry.cjs' : 'entry.js');
          const to = flags.includes('--splitting') ? ['--outdir', out] : ['-o', file];
          const built = await runZntc(['--bundle', source, `--target=${target}`, ...to, ...flags]);
          expect(built.exitCode, label + built.stderr).toBe(0);
          const result = await runNode(file);
          expect(result.stderr, label).toBe('');
          expect(result.stdout, label).toBe(native.stdout);
          if (!whole) expect(readFileSync(file, 'utf8'), label).not.toMatch(/UNUSED|TEXTS/);
        }
    });
  }
});
