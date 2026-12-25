import { describe, expect, test } from 'bun:test';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

const sheet = 'globalThis.CSSStyleSheet = class { replaceSync(css) { this.css = css; } };';

async function run(files: Record<string, string>, args: string[] = [], file = 'out/main.js') {
  const { dir, cleanup } = await createFixture({
    'out/package.json': '{"type":"module"}',
    ...files,
  });
  try {
    const built = await runZntcInDir(dir, [
      '--bundle',
      join(dir, 'main.js'),
      '--format=esm',
      ...(args.includes('--splitting') ? ['--outdir', 'out'] : ['-o', file]),
      ...args,
    ]);
    writeFileSync(join(dir, 'run.mjs'), `${sheet} await import("./${file}");`);
    const ran = Bun.spawnSync(['node', join(dir, 'run.mjs')]);
    return { ...built, printed: (ran.stdout.toString() + ran.stderr.toString()).trim() };
  } finally {
    await cleanup();
  }
}

describe('import attributes choose how a file is read', () => {
  const files = {
    'data.txt': 'h\u00e9',
    'data.unknown': '{"a":1}',
    'code.js': 'export default "ran";',
    'more.js':
      'import text from "./data.unknown" with { type: "text" }; export const again = text;',
    'main.js': `
      import text from './data.txt' with { type: 'text' };
      import bytes from './data.txt' with { type: 'bytes' };
      import json from './data.unknown' with { type: 'json' };
      import raw from './data.unknown' with { "type": "text" };
      import source from './code.js' with { type: 'text' };
      import ran from './code.js';
      import { again } from './more.js';
      const lazy = await import('./data.unknown', { with: { type: 'json' } });
      console.log(JSON.stringify([
        text, bytes instanceof Uint8Array, [...bytes], json.a, raw, source, ran, again, lazy.default.a,
      ]));`,
  };
  const expected = [
    'h\u00e9',
    true,
    [104, 195, 169],
    1,
    '{"a":1}',
    files['code.js'],
    'ran',
    '{"a":1}',
    1,
  ];

  for (const args of [[], ['--minify'], ['--splitting'], ['--target=es2017']]) {
    // Top-level await cannot be lowered in ES modules, so that target runs without it.
    const main = args[0]?.startsWith('--target')
      ? files['main.js'].replace(/const lazy.*/, 'const lazy = { default: { a: 1 } };')
      : files['main.js'];
    test(['default', ...args].join(' '), async () => {
      const result = await run({ ...files, 'main.js': main }, args);
      expect(result.exitCode, result.stderr).toBe(0);
      expect(result.printed).toBe(JSON.stringify(expected));
    });
  }
});

describe('import with type "css"', () => {
  test('is a constructed stylesheet', async () => {
    const result = await run({
      'theme.css': '.a { content: "\\201C"; background: url(#mask) }',
      'main.js': `import a from './theme.css' with { type: 'css' };
        import b from './theme.css' with { type: 'css' };
        console.log(a instanceof CSSStyleSheet, a === b, a.css);`,
    });
    expect(result.exitCode, result.stderr).toBe(0);
    expect(result.printed).toBe('true true .a { content: "\\201C"; background: url(#mask) }');
  });

  for (const [name, css, message] of [
    ['a relative url()', '.a { background: url(./a.png) }', 'cannot use a relative url()'],
    ['@import', '@import "./b.css"; .a {}', 'cannot use @import'],
  ]) {
    test(`${name} in it is an error`, async () => {
      const main = "import s from './theme.css' with { type: 'css' }; console.log(s);";
      const result = await run({ 'theme.css': css, 'b.css': '', 'a.png': '', 'main.js': main });
      expect(result.exitCode).not.toBe(0);
      expect(result.stderr).toContain('theme.css');
      expect(result.stderr).toContain(message);
    });
  }
});
