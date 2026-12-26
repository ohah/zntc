import { afterEach, describe, expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

const FILES: Record<string, string> = {
  'package.json': '{"type":"module"}',
  // A name that the source gives by its place, not by its text.
  'functions.js': `
    import d from './default.js';
    const arrow = () => 1;
    const { taken = () => 2 } = {};
    let later; later = function () {};
    const object = { ['computed']: () => 3, method: () => 4, 'with space': () => 5 };
    // The name must not become a variable that hides the outer one.
    let again = (n) => (n ? again(n - 1) : 'end'); const first = again; again = () => 'other';
    console.log([d, arrow, taken, later, object.computed, object.method, object['with space'], first].map((f) => f.name).join('|'), first(1));`,
  'default.js': 'export default function (n) { return n; }',
  'classes.js': `
    import D from './class.js';
    const C = class { static read() { return C.name; } };
    const key = Symbol('key');
    const object = { [key]: () => 1, [String('text')]: class {}, ['__proto__']: () => 2 };
    console.log([D, C, object[key], object.text, object.__proto__].map((f) => f.name).join('|'), C.read());`,
  'class.js': 'export default class {}',
  // `b` calls the default function of `a` before `a` has run.
  'circle.js': "import f from './a.js'; console.log(globalThis.early, f.name);",
  'a.js': "import './b.js'; export default function () { return 'called'; }",
  'b.js': "import f from './a.js'; globalThis.early = f() + ' ' + f.name;",
};

describe('names of anonymous functions (--target=es5)', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  // [entry, does it need the helper?]
  for (const [entry, helper] of [
    ['functions.js', false],
    ['classes.js', true],
    ['circle.js', true],
  ] as const) {
    for (const args of [
      ['--format=esm'],
      ['--format=cjs'],
      ['--format=iife'],
      ['--minify-syntax'],
    ]) {
      test(`${entry}: ${args.join(' ')}`, async () => {
        const created = await createFixture(FILES);
        cleanup = created.cleanup;
        const file = join(created.dir, args[0] === '--format=cjs' ? 'out.cjs' : 'out.mjs');
        const source = join(created.dir, entry);
        const built = await runZntc(['--bundle', source, '--target=es5', '-o', file, ...args]);
        expect(built.exitCode, built.stderr).toBe(0);
        const native = await runNode(source);
        expect(native.stdout).not.toBe('');
        expect((await runNode(file)).stdout).toBe(native.stdout);
        const text = readFileSync(file, 'utf8');
        expect(text.includes('var __name = ')).toBe(helper);
        if (entry === 'circle.js') expect(text).not.toContain('__namedProperty');
      });
    }
  }
});
