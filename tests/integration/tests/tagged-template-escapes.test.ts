import { expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// A tag may get \1 or \u that means nothing. That says nothing about the templates behind it.
test('templates behind a tagged one with an escape that has no meaning', async () => {
  const { dir, cleanup } = await createFixture({
    'entry.mjs': `const raw = String.raw;
const all = [
  raw\`\\1\`,
  \`plain\`,
  raw\`\${1}\\u\${2}\\xg\`,
  \`a\${3}b\${4}c\`,
  raw\`\\u{\${\`in\${5}\`}\`,
];
console.log(JSON.stringify(all));`,
    'wrong.mjs': 'const raw = String.raw`\\1`; const text = `\\1`;',
  });
  try {
    const source = await runNode(join(dir, 'entry.mjs'));
    for (const flags of [[], ['--target=es5'], ['--bundle', '--minify']]) {
      const out = join(dir, 'out.mjs');
      const built = await runZntc([join(dir, 'entry.mjs'), ...flags, '-o', out]);
      expect(built.exitCode, built.stderr).toBe(0);
      expect((await runNode(out)).stdout, flags.join(' ')).toBe(source.stdout);
    }
    const wrong = await runZntc([join(dir, 'wrong.mjs')]);
    expect(wrong.exitCode).not.toBe(0);
    expect(wrong.stderr.match(/Invalid escape sequence/g)?.length).toBe(1);
  } finally {
    await cleanup();
  }
});
