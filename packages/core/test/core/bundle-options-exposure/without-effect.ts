import {
  build,
  buildSync,
  describe,
  expect,
  join,
  mkdirSync,
  mkdtempSync,
  rmSync,
  test,
  tmpdir,
  writeFileSync,
} from '../helpers';
import { dirname } from 'node:path';

// Options that were accepted and had no effect, with splitting or in a synchronous build.
describe('BundleOptions: 전체 옵션 노출 > options that had no effect', () => {
  const files: Record<string, string> = {
    'src/pages/main.js':
      "import { dep } from 'dep'; import('./lazy.js'); console.log(dep, 'MAIN'); window.first = 1; window.second = 2; window.third = 3;",
    'src/pages/lazy.js': "import { shared } from '../shared.js'; console.log(shared, 'LAZY');",
    'src/shared.js': "export const shared = 'SHARED';",
    'node_modules/dep/package.json': '{"name":"dep"}',
    'node_modules/dep/index.js': "export const dep = 'DEP';",
  };
  const withFiles = async (work: (dir: string) => Promise<void>) => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-without-effect-'));
    try {
      for (const [name, text] of Object.entries(files)) {
        mkdirSync(dirname(join(dir, name)), { recursive: true });
        writeFileSync(join(dir, name), text);
      }
      await work(dir);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  };
  const inputOf = (dir: string) => ({
    entryPoints: [join(dir, 'src/pages/main.js')],
    splitting: true,
  });

  test('outbase is where [dir] in names begins', () =>
    withFiles(async (dir) => {
      const names = { entryNames: '[dir]/[name]', chunkNames: '[name]' };
      const pathsOf = (result: { outputFiles: { path: string }[] }) =>
        result.outputFiles.map(({ path }) => path).sort();
      expect(pathsOf(await build({ ...inputOf(dir), ...names }))).toEqual(['lazy.js', 'main.js']);
      expect(pathsOf(await build({ ...inputOf(dir), ...names, outbase: dir }))).toEqual([
        'lazy.js',
        'src/pages/main.js',
      ]);
      // As the command line has it, from the folder of the process.
      const here = process.cwd();
      process.chdir(dir);
      try {
        expect(pathsOf(await build({ ...inputOf(dir), ...names, outbase: 'src' }))).toEqual([
          'lazy.js',
          'pages/main.js',
        ]);
      } finally {
        process.chdir(here);
      }
    }));

  test('lineLimit and sourcemapDebugIds with splitting', () =>
    withFiles(async (dir) => {
      const result = await build({
        ...inputOf(dir),
        minify: true,
        lineLimit: 20,
        sourcemap: true,
        sourcemapDebugIds: true,
      });
      const main = result.outputFiles.find(({ path }) => path === 'main.js')!;
      const code = main.text.split('\n').filter((line) => !line.startsWith('//'));
      expect(code.length).toBeGreaterThan(3);
      // The lines moved, and the map with them.
      const map = JSON.parse(result.outputFiles.find(({ path }) => path === 'main.js.map')!.text);
      const mapped = map.mappings.split(';').filter(Boolean);
      expect(mapped.length).toBeGreaterThan(3);

      const ids = result.outputFiles
        .filter(({ path }) => path.endsWith('.js'))
        .map(({ path, text }) => {
          const id = /\/\/# debugId=([0-9a-f-]{36})\n$/.exec(text)?.[1];
          const json = result.outputFiles.find((file) => file.path === `${path}.map`)!.text;
          expect(JSON.parse(json).debugId).toBe(id);
          return id;
        });
      expect(ids).toHaveLength(2);
      expect(new Set(ids).size).toBe(2);
      expect(ids).not.toContain(undefined);
    }));

  test('disableHierarchicalLookup', () =>
    withFiles(async (dir) => {
      const input = inputOf(dir);
      expect((await build(input)).errors).toEqual([]);
      const { errors } = await build({ ...input, disableHierarchicalLookup: true });
      expect(errors.map(({ specifier }) => specifier)).toEqual(['dep']);
    }));

  test('manualChunks in buildSync, also when the function throws', () =>
    withFiles(async (dir) => {
      const seen: string[] = [];
      const result = buildSync({
        ...inputOf(dir),
        chunkNames: '[name]',
        manualChunks(id, { getModuleInfo }) {
          seen.push(id);
          if (id.endsWith('lazy.js')) throw new Error('left to the bundler');
          return getModuleInfo(id)?.isEntry === false && id.includes('dep') ? 'by-hand' : null;
        },
      });
      expect(result.errors).toEqual([]);
      expect(seen.some((id) => id.endsWith('main.js'))).toBe(true);
      const chunk = result.outputFiles.find(({ path }) => path === 'by-hand.js');
      expect(chunk?.text).toContain('DEP');
    }));
});
