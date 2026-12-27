import { expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';
import { SourceMap } from 'node:module';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

const source =
  String.raw`console.log(JSON.stringify(["\u1d41\uac00\uD83D\uDE03\u{1f680}", "marker", '\\uabcd', "\uD800", "\uDC00", "\u2028\u2029", "\u202e", "\u003c/script>", "\u0022", "a\"b", 'c\'d']));` +
  '\nconsole.log(String.raw`\\u1D41`);\n';

for (const args of [
  ['--minify'],
  ['--bundle', '--minify', '--quotes=single'],
  ['--bundle', '--minify', '--ascii-only'],
  ['--bundle', '--minify', '--target=es5'],
  ['--bundle', '--minify-whitespace'],
]) {
  test('escaped Unicode in strings ' + args.join(' '), async () => {
    const { dir, cleanup } = await createFixture({ 'entry.js': source });
    try {
      const input = join(dir, 'entry.js');
      const out = join(dir, 'out.js');
      const built = await runZntc([input, ...args, '--sourcemap', '-o', out]);
      expect(built.exitCode, built.stderr).toBe(0);
      const expected = await runNode(input);
      const actual = await runNode(out);
      expect(expected.stderr).toBe('');
      expect(actual.stderr).toBe('');
      expect(actual.stdout).toBe(expected.stdout);
      const output = readFileSync(out, 'utf8');
      if (args.includes('--ascii-only')) expect(output).not.toMatch(/[^\x00-\x7f]/u);
      else if (args.includes('--minify')) expect(output).toContain('ᵁ가😃🚀');
      else expect(output).toContain('\\u1d41');
      expect(output).not.toContain('</script>');
      expect(output).not.toMatch(/[\u2028\u2029\u202e]/u);
      const lines = output.split('\n');
      const line = lines.findIndex((text) => text.includes('marker'));
      const map = new SourceMap(JSON.parse(readFileSync(out + '.map', 'utf8')));
      const mark = map.findEntry(line, lines[line].indexOf('marker') - 1);
      expect(mark.originalLine).toBe(0);
      expect(mark.originalColumn).toBe(source.indexOf('"marker"'));
    } finally {
      await cleanup();
    }
  });
}
