import { afterEach, describe, expect, test } from 'bun:test';
import { readdirSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// Template strings, spreads, computed keys and array patterns in old syntax. Every program prints its
// results and the order of what it calls, and has to print the same as in Node.
const PROGRAMS = join(import.meta.dir, '../fixtures/es5-values');

const FORMS: Record<string, string[]> = {
  es5: ['--target=es5'],
  'es5 with short texts': ['--target=es5', '--minify', '--keep-names'],
  'es5 in one file': ['--bundle', '--target=es5'],
  'es5 in one file with short texts': ['--bundle', '--target=es5', '--minify', '--keep-names'],
  es2015: ['--target=es2015'],
  es2017: ['--target=es2017'],
  'react native': ['--bundle', '--platform=react-native'],
};

describe('values in old syntax', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  const files = readdirSync(PROGRAMS).filter((name) => name !== 'prelude.mjs');
  for (const name of files) {
    test(name, async () => {
      const fixture = await createFixture({});
      cleanup = fixture.cleanup;
      const native = await runNode(join(PROGRAMS, name));
      expect(native.stderr).toBe('');
      expect(native.stdout).not.toBe('');
      for (const [form, flags] of Object.entries(FORMS)) {
        const out = join(fixture.dir, form.replaceAll(' ', '-'));
        const sources = flags.includes('--bundle') ? [name] : ['prelude.mjs', name];
        for (const source of sources) {
          const built = await runZntc([join(PROGRAMS, source), '-o', join(out, source), ...flags]);
          expect(built.exitCode, form + built.stderr).toBe(0);
        }
        const result = await runNode(join(out, name));
        expect(result.stderr, form).toBe('');
        expect(result.stdout, form).toBe(native.stdout);
      }
    });
  }
});
