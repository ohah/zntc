import { describe, expect, test } from 'bun:test';
import { mkdirSync, realpathSync } from 'node:fs';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { runInNewContext } from 'node:vm';
import { createFixture, runNode, runZntc } from './helpers';

// Outside of an ES module there is no import.meta. The address of the output takes its place.
const source = `import { late } from './late.mjs';
export const own = import.meta.url;
const { url } = import.meta;
globalThis.result = () => [own === url, late(), import.meta.env?.MODE ?? null];
if (typeof document === 'undefined') console.log(JSON.stringify(globalThis.result()));
`;
// Reads it when the script has ended, and with other things that are called like the globals.
const late = `export function late(document, globalThis, __zntcWorkerBase, __filename) {
  return new URL('./data.json', import.meta.url).href;
}
`;

const formats = [
  ['--format=cjs'],
  ['--format=cjs', '--platform=neutral'],
  ['--format=cjs', '--minify'],
  ['--format=cjs', '--target=es5'],
  ['--format=umd', '--global-name=Lib'],
];

describe('import.meta.url in an output that is not an ES module', () => {
  for (const flags of [...formats, ['--format=iife'], ['--format=iife', '--minify']]) {
    test(`a script of a page: ${flags.join(' ')}`, async () => {
      const { dir, cleanup } = await createFixture({ 'entry.mjs': source, 'late.mjs': late });
      try {
        const out = join(dir, 'out.js');
        const built = await runZntc(['--bundle', join(dir, 'entry.mjs'), ...flags, '-o', out]);
        expect(built.exitCode, built.stderr).toBe(0);
        const code = await Bun.file(out).text();
        const run = (document: object | undefined, location?: object) => {
          const context: Record<string, unknown> = {
            URL,
            document,
            location,
            module: {},
            exports: {},
          };
          if (!document) context.console = { log() {} };
          runInNewContext(code, context);
          if (document) (document as { currentScript: null }).currentScript = null;
          return (context.result as () => unknown[])();
        };
        const page = 'https://page.test/app/';
        const script = { src: 'https://cdn.test/js/out.js' };
        expect(run({ baseURI: page, currentScript: script })).toEqual([
          true,
          'https://cdn.test/js/data.json',
          null,
        ]);
        expect(run({ baseURI: page, currentScript: null })[1]).toBe(`${page}data.json`);
        expect(run(undefined, { href: 'https://cdn.test/w/worker.js' })[1]).toBe(
          'https://cdn.test/w/data.json',
        );
        // The next bundler for browsers cannot find Node's modules.
        expect(code).not.toMatch(/require\(/);
      } finally {
        await cleanup();
      }
    });
  }

  for (const flags of formats) {
    test(`in Node: ${flags.join(' ')}`, async () => {
      const { dir, cleanup } = await createFixture({ 'entry.mjs': source, 'late.mjs': late });
      try {
        const folder = join(dir, 'a b#c%20?ä[1]');
        mkdirSync(folder);
        const out = join(folder, 'out.cjs');
        const built = await runZntc(['--bundle', join(dir, 'entry.mjs'), ...flags, '-o', out]);
        expect(built.exitCode, built.stderr).toBe(0);
        const [same, address, mode] = JSON.parse((await runNode(out)).stdout);
        expect([same, mode]).toEqual([true, null]);
        expect(Bun.fileURLToPath(address)).toBe(join(realpathSync(folder), 'data.json'));
      } finally {
        await cleanup();
      }
    });
  }

  for (const flags of [[], ['--minify'], ['--target=es5'], ['--platform=neutral']]) {
    test(`one file as CommonJS: ${flags.join(' ') || 'plain'}`, async () => {
      const { dir, cleanup } = await createFixture({
        'entry.mjs': `import { createRequire } from 'node:module';
const __zntcFileUrl = 1;
const read = (document, __filename) => import.meta.url;
console.log(read(), createRequire(import.meta.url)('./data.json').value, __zntcFileUrl);`,
        'plain.js': 'console.log(import.meta.url);',
        'mode.mjs': 'export const mode = import.meta.env?.MODE;',
        'data.json': '{"value":7}',
      });
      try {
        const convert = async (name: string) => {
          const out = join(dir, `${name}.cjs`);
          const file = join(dir, name);
          const built = await runZntc([file, '--format=cjs', ...flags, '-o', out]);
          expect(built.exitCode, built.stderr).toBe(0);
          return out;
        };
        const entry = await convert('entry.mjs');
        expect((await runNode(entry)).stdout).toBe(
          `${pathToFileURL(realpathSync(entry)).href} 7 1`,
        );
        const plain = await convert('plain.js');
        expect((await runNode(plain)).stdout).toBe(pathToFileURL(realpathSync(plain)).href);
        expect(await Bun.file(await convert('mode.mjs')).text()).not.toContain('document');
      } finally {
        await cleanup();
      }
    });
  }

  for (const flags of [[], ['--target=es5']]) {
    test(`taken apart, next to other names: ${flags.join(' ') || 'plain'}`, async () => {
      const { dir, cleanup } = await createFixture({
        'entry.mjs': `const { url } = import.meta;
console.log(url, import.meta.env?.MODE ?? null, import.meta.env?.OTHER ?? 1);`,
      });
      try {
        const out = join(dir, 'out.cjs');
        const args = ['--bundle', join(dir, 'entry.mjs'), '--format=cjs', ...flags, '-o', out];
        const built = await runZntc(args);
        expect(built.exitCode, built.stderr).toBe(0);
        expect((await runNode(out)).stdout).toBe(`${pathToFileURL(realpathSync(out)).href} null 1`);
      } finally {
        await cleanup();
      }
    });
  }

  test('only an output that reads it gets the address', async () => {
    const { dir, cleanup } = await createFixture({
      'entry.mjs': '// import.meta.url\nconsole.log(import.meta.env?.MODE);',
      'native.mjs': 'console.log(import.meta.url);',
    });
    try {
      const plain = await runZntc(['--bundle', join(dir, 'entry.mjs'), '--format=cjs']);
      expect(plain.stdout).not.toContain('document');
      const native = join(dir, 'native.mjs');
      for (const flags of [['--platform=node', '--format=cjs'], ['--platform=react-native']]) {
        const built = await runZntc(['--bundle', native, ...flags]);
        expect(built.stdout, flags.join(' ')).not.toContain('document.currentScript');
      }
    } finally {
      await cleanup();
    }
  });
});
