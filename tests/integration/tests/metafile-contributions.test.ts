import { afterEach, describe, expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

type Output = {
  bytes: number;
  entryPoint?: string;
  imports: { path: string; kind: string; external?: boolean }[];
  exports: string[];
  inputs: Record<string, { bytesInOutput: number }>;
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

async function bundle(files: Record<string, string>, args: string[]) {
  const fixture = await createFixture(files);
  cleanup = fixture.cleanup;
  const read = (name: string) => readFileSync(join(fixture.dir, name), 'utf8');
  const flags = ['--bundle', 'index.js', '--format=esm', '--outdir', 'dist', ...args];
  const analyze = args.includes('--analyze');
  const result = await runZntcInDir(
    fixture.dir,
    analyze ? flags : [...flags, '--metafile=meta.json'],
  );
  expect(result.exitCode, result.stderr).toBe(0);
  const { outputs }: { outputs: Record<string, Output> } = JSON.parse(
    analyze ? result.stderr : read('meta.json'),
  );
  for (const [name, out] of Object.entries(outputs)) {
    expect(out.bytes, name).toBe(Buffer.byteLength(read(name)));
    expect(
      Object.values(out.inputs).reduce((n, part) => n + part.bytesInOutput, 0),
    ).toBeLessThanOrEqual(out.bytes);
  }
  return { outputs, read, fixture, flags };
}

// Only the text between the markers belongs to a plain (unwrapped) module.
function regionBytes(text: string, file: string) {
  const start = '//#region ' + file + '\n';
  expect(text).toContain(start);
  return { bytesInOutput: Buffer.byteLength(text.split(start)[1].split('//#endregion')[0]) };
}

const source = {
  'index.js': `import { answer } from './lib.js'; import 'bare';
export const result = [answer, "hello😄 quote ' zzzz"];
import("./lazy.js").then(console.log);`,
  'lib.js': 'export const answer = "💡"; export const gone = "UNUSED";',
  'lazy.js': 'export const later = 123;',
};

describe('metafile contributions', () => {
  for (const args of [[], ['--sourcemap', '--line-limit=30']]) {
    test('one file ' + args.join(' '), async () => {
      const { outputs, read, fixture, flags } = await bundle(source, ['--external:bare', ...args]);
      const out = outputs['dist/bundle.js'];
      const text = read('dist/bundle.js');
      expect(out.entryPoint).toBe('index.js');
      expect(out.exports).toEqual(['result']);
      expect(out.imports).toEqual([{ path: 'bare', kind: 'import-statement', external: true }]);
      expect(text).not.toContain('UNUSED');
      expect(out.inputs['lib.js']).toEqual(regionBytes(text, 'lib.js'));
      expect(out.inputs['index.js']).toEqual(regionBytes(text, 'index.js'));
      expect(out.inputs['lazy.js'].bytesInOutput).toBeGreaterThan(0);
      expect(out.inputs['lazy.js'].bytesInOutput).toBeLessThan(
        regionBytes(text, 'lazy.js').bytesInOutput,
      );
      const plain = await runZntcInDir(fixture.dir, flags);
      expect(plain.exitCode, plain.stderr).toBe(0);
      expect(read('dist/bundle.js')).toBe(text);
    });
  }

  test('split chunks after escapes, newlines and final import paths', async () => {
    const { outputs, read } = await bundle(source, [
      '--external:bare',
      '--splitting',
      '--ascii-only',
      '--quotes=single',
      '--line-limit=39',
    ]);
    const lazy = Object.keys(outputs).find((path) => outputs[path].entryPoint === 'lazy.js')!;
    expect(lazy).toMatch(/^dist\/lazy-[a-z0-9]+\.js$/);
    const out = outputs['dist/index.js'];
    const text = read('dist/index.js');
    expect(text).toContain(lazy.slice(5));
    expect(text).not.toContain('💡');
    expect(out.inputs).toEqual({
      'lib.js': regionBytes(text, 'lib.js'),
      'index.js': regionBytes(text, 'index.js'),
    });
    expect(out.imports).toContainEqual({ path: lazy, kind: 'dynamic-import' });
    expect(outputs[lazy].exports).toEqual(['later']);
    expect(outputs[lazy].inputs).toEqual({ 'lazy.js': regionBytes(read(lazy), 'lazy.js') });
  });

  test('CSS shared by multiple outputs, prefix rules and detached license comments', async () => {
    const shared = '.shared { color: green; }\n';
    const theme = '.theme { color: blue; }\n';
    const { outputs, read } = await bundle(
      {
        'index.js': 'import "./style.css"; import "./shared.css"; import("./lazy.js");',
        'lazy.js': 'import "./shared.css"; import "./other.css"; export const later = 123;',
        'shared.css': shared,
        'style.css':
          '@charset "UTF-8"; @import "./theme.css"; @layer first; /*!license */ .style { color: purple; }',
        'theme.css': theme,
        'other.css': '.other { color: orange; }\n',
      },
      ['--splitting', '--legal-comments=eof'],
    );
    for (const path of ['dist/index.css', 'dist/lazy.css']) {
      expect(read(path)).toContain(shared);
      expect(outputs[path].inputs['shared.css']).toEqual({
        bytesInOutput: Buffer.byteLength(shared),
      });
      expect(outputs[path].exports).toEqual([]);
    }
    const main = read('dist/index.css');
    expect(main).toContain('@layer first;');
    expect(main).toContain('/*!license */');
    expect(outputs['dist/index.css'].inputs['style.css']).toEqual({
      bytesInOutput:
        Buffer.byteLength(main.split('\n/*!license */')[0]) - Buffer.byteLength(shared + theme),
    });
    expect(outputs['dist/lazy.css'].inputs['style.css']).toBeUndefined();
  });

  for (const minify of [false, true]) {
    test('analyze counts the CommonJS body without its factory, minify=' + minify, async () => {
      const { outputs, read } = await bundle(
        {
          'index.js': 'import value from "./dep.cjs"; console.log(value);',
          'dep.cjs': 'module.exports = "hi🙂";',
        },
        ['--analyze', ...(minify ? ['--minify'] : [])],
      );
      const text = read('dist/bundle.js');
      const body = text.match(/\w+\.exports\s*=\s*"hi🙂"(?:;\n)?/)![0];
      expect(outputs['dist/bundle.js'].inputs['dep.cjs']).toEqual({
        bytesInOutput: Buffer.byteLength(body),
      });
    });
  }

  test('preserved modules list final paths and public re-exports', async () => {
    const { outputs } = await bundle(
      {
        'index.js': 'export * from "./lib.js"; export const own = 123;',
        'lib.js': 'export const dep = 42;',
      },
      ['--preserve-modules'],
    );
    expect(outputs['dist/index.js'].imports).toContainEqual({
      path: 'dist/lib.js',
      kind: 'import-statement',
    });
    expect(outputs['dist/index.js'].exports).toEqual(['dep', 'own']);
    expect(outputs['dist/lib.js'].exports).toEqual(['dep']);
    expect(outputs['dist/lib.js'].entryPoint).toBeUndefined();
  });
});

test('CommonJS entry exported to a split ES module', async () => {
  const { outputs } = await bundle({ 'index.js': 'module.exports = 123;' }, ['--splitting']);
  expect(outputs['dist/index.js'].exports).toEqual(['default']);
});
