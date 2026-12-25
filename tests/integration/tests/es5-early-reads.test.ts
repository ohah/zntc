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
});
