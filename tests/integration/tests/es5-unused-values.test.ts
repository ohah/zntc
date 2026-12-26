import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// What nobody uses has to leave the bundle in old syntax, too: a template string that became a call
// of "concat", an object with computed keys that became several calls, a function with a name.
const LIBRARY = `
const word = 'word';
const other = [word, 'more'];
export const used = 'used';
export const template = \`unused-template \${word} and \${other}\`;
export const constantKeys = { [1]: 'unused-number', [-1]: 'unused-negative', [\`a\`]: 'unused-text' };
export const symbolKeys = { [Symbol.iterator]() { return 'unused-symbol'; }, a: 1 };
export const variableKeys = { a: 1, [word]: 'unused-variable', b: 2 };
export const memberKeys = { [other[1]]: other, [other.length]() { return 'unused-member'; } };
export const arrow = () => 'unused-arrow';
export const Class = class { method() { return 'unused-class'; } };
`;

// Each of these calls something, so it stays without a reader.
const EFFECTS = `
export const used = 'used';
const log = (value) => { console.log(value); return value; };
export const template = \`\${log('template')} text\`;
export const text = \`\${{ toString() { console.log('text'); return ''; } }} text\`;
export const keys = { [log('key')]: 1 };
export const values = { ['a' + used]: log('value') };
`;

test('separate CommonJS files for ES5 find the helper that runs them', async () => {
  const fixture = await createFixture({
    'package.json': '{"type":"module"}',
    'main.js': "export { used } from './library.js'; export * as whole from './library.js';",
    'library.js': 'export const used = 1; export let other = [...[2, 3]];',
  });
  try {
    const out = join(fixture.dir, 'out');
    const flags = ['--format=cjs', '--preserve-modules', '--target=es5', '--outdir', out];
    const built = await runZntc(['--bundle', join(fixture.dir, 'main.js'), ...flags]);
    expect(built.exitCode, built.stderr).toBe(0);
    await Bun.write(join(out, 'package.json'), '{}');
    await Bun.write(join(out, 'read.js'), "console.log(JSON.stringify(require('./main.js')));");
    const { stdout, stderr } = await runNode(join(out, 'read.js'));
    expect(stderr).toBe('');
    expect(stdout).toBe('{"used":1,"whole":{"used":1,"other":[2,3]}}');
  } finally {
    await fixture.cleanup();
  }
});

describe('unused values in old syntax', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  async function build(library: string, main: string, flags: string[]) {
    const fixture = await createFixture({ 'main.mjs': main, 'library.mjs': library });
    cleanup = fixture.cleanup;
    const out = join(fixture.dir, 'out.mjs');
    const built = await runZntc(['--bundle', join(fixture.dir, 'main.mjs'), '-o', out, ...flags]);
    expect(built.exitCode, built.stderr).toBe(0);
    const { stdout, stderr } = await runNode(out);
    expect(stderr).toBe('');
    return { stdout, text: await Bun.file(out).text() };
  }

  const FORMS = [
    ['--target=es5'],
    ['--target=es5', '--minify'],
    ['--target=es5', '--keep-names'],
    ['--target=es2015', '--keep-names'],
  ];

  for (const flags of FORMS) {
    test(`leave the bundle with ${flags.join(' ')}`, async () => {
      const main = "import { used } from './library.mjs'; console.log(used);";
      const { stdout, text } = await build(LIBRARY, main, flags);
      expect(stdout).toBe('used');
      expect(text).not.toContain('unused');
      // The functions that only the dropped values called.
      expect(text).not.toMatch(/__(?:classMethods|classCallCheck|publicField|toConsumableArray)\b/);
      if (flags.includes('--target=es5')) expect(text.length).toBeLessThan(1200);
    });

    test(`are complete when they are read with ${flags.join(' ')}`, async () => {
      const main = `import * as all from './library.mjs';
console.log(all.template, JSON.stringify([all.constantKeys, all.variableKeys, all.memberKeys, all.memberKeys[2]()]));
console.log(all.symbolKeys[Symbol.iterator](), all.symbolKeys.a, all.arrow(), new all.Class().method());`;
      const { stdout } = await build(LIBRARY, main, flags);
      expect(stdout).toBe(
        'unused-template word and word,more [{"1":"unused-number","-1":"unused-negative","a":"unused-text"},{"a":1,"word":"unused-variable","b":2},{"more":["word","more"]},"unused-member"]\n' +
          'unused-symbol 1 unused-arrow unused-class',
      );
    });

    test(`stay when they call something with ${flags.join(' ')}`, async () => {
      const main = "import { used } from './library.mjs'; console.log(used);";
      const { stdout } = await build(EFFECTS, main, flags);
      expect(stdout).toBe('template\ntext\nkey\nvalue\nused');
    });
  }
});
