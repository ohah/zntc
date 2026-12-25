import { afterEach, describe, expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

const FORMATS = ['esm', 'cjs', 'iife'] as const;
// Prints what reading a name gives, as Node does it.
const SEE = `globalThis.see = (read) => { try { return read(); } catch (e) { return e.name; } };`;

describe('reads of an export before it is initialized (--target=es5)', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  async function bundle(files: Record<string, string>, args: string[]) {
    const created = await createFixture({ 'package.json': '{"type":"module"}', ...files });
    cleanup = created.cleanup;
    const file = join(created.dir, args.includes('--format=cjs') ? 'out.cjs' : 'out.mjs');
    const entry = join(created.dir, 'index.js');
    const built = await runZntc(['--bundle', entry, '--target=es5', '-o', file, ...args]);
    if (built.exitCode !== 0) throw new Error(built.stderr);
    const native = (await runNode(entry)).stdout.trim();
    return {
      native,
      output: (await runNode(file)).stdout.trim(),
      text: readFileSync(file, 'utf8'),
    };
  }

  // The text for an output of several files is ten times as long.
  test.each(FORMATS)('a file of a circle is checked by a short helper (%s)', async (format) => {
    const files = {
      'index.js': "import './see.js'; import { a } from './a.js'; console.log(a, globalThis.b);",
      'see.js': SEE,
      'a.js': "import './b.js'; export const a = 'a';",
      'b.js': "import { a } from './a.js'; globalThis.b = see(() => a);",
    };
    const { native, output, text } = await bundle(files, [`--format=${format}`]);
    expect(native).toBe('a ReferenceError');
    expect(output).toBe(native);
    expect(text).toContain('__tdz');
    expect(text.length).toBeLessThan(1700);
  });

  // [files, can a file run too early here?]
  const CASES: Record<string, [Record<string, string>, boolean]> = {
    'files in a line': [
      {
        'index.js':
          "import { a } from './a.js'; import { c } from './c.js'; console.log(a, a + 1, c());",
        'a.js': "import { b } from './b.js'; export const a = b + 1;",
        'b.js': 'export let b = 1; b++;',
        'c.js': "export function c() { return 'c'; }",
      },
      false,
    ],
    'import() of a file that imports back': [
      {
        'index.js': "import './a.js';",
        'a.js': "export const a = 'a'; import('./b.js').then((m) => console.log(m.b));",
        'b.js': "import { a } from './a.js'; export const b = a + 'b';",
      },
      false,
    ],
    'a file that the circle needs first': [
      {
        'index.js': "import { f } from './r.js'; console.log(globalThis.r, f());",
        'r.js':
          "import './see.js'; import { p } from './p.js'; import './x.js'; export function f() { return p; }",
        'x.js': "import { f } from './r.js'; globalThis.r = see(f);",
        'p.js': "export const p = 'p';",
      },
      false,
    ],
    'a file that imports itself': [
      {
        'index.js': "import './see.js'; import { a } from './a.js'; console.log(a, globalThis.b);",
        'a.js':
          "import { a as b } from './a.js'; globalThis.b = see(() => b); export const a = 'a';",
      },
      true,
    ],
    'a file next to the circle, called too early': [
      {
        'index.js':
          "import './see.js'; import { f } from './r.js'; console.log(globalThis.r, f());",
        'r.js': "import './x.js'; import { p } from './p.js'; export function f() { return p; }",
        'x.js': "import { f } from './r.js'; globalThis.r = see(f);",
        'p.js': "export const p = 'p';",
      },
      true,
    ],
    'a file behind that one': [
      {
        'index.js':
          "import './see.js'; import { f } from './r.js'; console.log(globalThis.r, f());",
        'r.js': "import './x.js'; import { g } from './m.js'; export function f() { return g(); }",
        'x.js': "import { f } from './r.js'; globalThis.r = see(f);",
        'm.js': "import { p } from './p.js'; export function g() { return p; }",
        'p.js': "export const p = 'p';",
      },
      true,
    ],
  };
  for (const [name, [files, early]] of Object.entries(CASES)) {
    for (const args of [...FORMATS.map((format) => [`--format=${format}`]), ['--minify']]) {
      test(`${name}: ${args.join(' ')}`, async () => {
        const { native, output, text } = await bundle({ 'see.js': SEE, ...files }, args);
        expect(output).toBe(native);
        if (native.includes('ReferenceError')) expect(early).toBe(true);
        // Neither flags nor the helper where all files run in order.
        if (!early) expect(text).not.toMatch(/__initialized|__tdz|\$td/);
      });
    }
  }

  // Node refuses such a require(), so the expected text stands here.
  test('a circle through require()', async () => {
    const files = {
      'index.js': "import './see.js'; import { a } from './a.js'; console.log(a(), globalThis.b);",
      'a.js': "import './b.cjs'; export const x = 'x'; export const a = () => x;",
      'b.cjs': "globalThis.b = see(() => require('./c.js').c());",
      'c.js': "import { x } from './a.js'; export const c = () => see(() => x);",
    };
    const { output } = await bundle({ 'see.js': SEE, ...files }, []);
    expect(output).toBe('x ReferenceError');
  });

  test('a file checks its own names, in order or not', async () => {
    const files = {
      'index.js': "import './see.js'; import { early, x } from './a.js'; console.log(early, x);",
      'a.js': 'const read = () => x; export const early = see(read); export let x = 1;',
    };
    const { native, output } = await bundle({ 'see.js': SEE, ...files }, []);
    expect(native).toBe('ReferenceError 1');
    expect(output).toBe(native);
  });
});
