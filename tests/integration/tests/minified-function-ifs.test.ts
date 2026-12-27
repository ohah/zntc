import { expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';
import { SourceMap } from 'node:module';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

const source = `
const events = [];
function record(name) { events.push(name); return name; }
function pick(a, b) {
  let x;
  if (!a) { record("marker-first"); record("marker-second"); }
  if (a) { if (b) x = record("marker-both"); }
  if (!b) ({ x } = { x: record('destructure') });
  if (!(a ?? b)) record('coalesced');
  if (a) return x; else { record("marker-false"); record('again'); }
  return record("marker-last");
}
function leave(a) {
  if (a) return record('left'); else record('fallthrough');
}
function keep(a, b) {
  if (a) if (b) return record('nested'); else record('inner-else');
  outer: { if (b) break outer; record('label'); }
}
for (const a of [true, false, null, 0]) {
  for (const b of [true, false]) {
    events.push(pick(a, b), leave(a), keep(a, b));
  }
}
console.log(JSON.stringify(events));
`;

for (const args of [
  ['--minify-syntax', '--minify-whitespace'],
  ['--bundle', '--minify'],
  ['--bundle', '--minify', '--target=es5'],
]) {
  test('short conditional statements ' + args.join(' '), async () => {
    const { dir, cleanup } = await createFixture({ 'input.js': source });
    try {
      const input = join(dir, 'input.js');
      const out = join(dir, 'out.js');
      const built = await runZntc([input, ...args, '--sourcemap', '-o', out]);
      expect(built.exitCode, built.stderr).toBe(0);
      const native = await runNode(input);
      const ran = await runNode(out);
      expect(native.stderr).toBe('');
      expect(ran.stderr).toBe('');
      expect(ran.stdout).toBe(native.stdout);
      const code = readFileSync(out, 'utf8');
      if (!args.includes('--bundle')) {
        expect(code).toContain('a||(record(');
        expect(code).toContain('a&&b&&(x=record(');
        expect(code).toContain('b||({x}=');
        expect(code).toContain('return a?x:(record(');
        expect(code).not.toContain('else record("fallthrough")');
      }
      const map = new SourceMap(JSON.parse(readFileSync(out + '.map', 'utf8')));
      const marks = [];
      for (const [line, text] of code.split('\n').entries()) {
        for (const match of text.matchAll(/"marker-[a-z]+"/g)) {
          const { originalLine, originalColumn } = map.findEntry(line, match.index);
          expect(source.split('\n')[originalLine].slice(originalColumn)).toStartWith(match[0]);
          marks.push(match[0]);
        }
      }
      expect(marks).toHaveLength(5);
    } finally {
      await cleanup();
    }
  });
}
