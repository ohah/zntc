import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { build, close, init, type BuildOptions } from '../../../packages/core/index';
import { createFixture, runZntcInDir } from './helpers';

// A file with a hash in its name may stay in a cache for ever. So a name must never stand for two
// different contents, and what a change does not reach should keep its name.

/** Each file has a text of its own, so that it can be found in the output. */
const FILES: Record<string, string> = {
  'main.js': `
    export const pages = {
      a: () => import('./a.js'),
      b: () => import('./b.js'),
      c: () => import('./c.js'),
    };
    console.log('MAIN_FILE');
  `,
  'a.js': `import { one } from './one.js'; import './a.css'; export default ['A_FILE', one];`,
  'b.js': `import { one } from './one.js'; import { two } from './two.js'; export default ['B_FILE', one, two];`,
  'c.js': `import { two } from './two.js'; import logo from './logo.svg'; export default ['C_FILE', two, logo];`,
  'one.js': `export const one = ['ONE_FILE'];`,
  'two.js': `export const two = ['TWO_FILE'];`,
  'a.css': `.a { content: 'CSS_FILE'; background: url('./dot.svg'); }`,
  'logo.svg': `<svg xmlns="http://www.w3.org/2000/svg"><title>LOGO_FILE</title></svg>`,
  'dot.svg': `<svg xmlns="http://www.w3.org/2000/svg"><title>DOT_FILE</title></svg>`,
};
const HASHED = {
  splitting: true,
  entryNames: '[name]-[hash]',
  chunkNames: '[name]-[hash]',
  cssNames: '[name]-[hash]',
  assetNames: '[name]-[hash]',
  loader: { '.svg': 'file' },
} satisfies Partial<BuildOptions>;

type Output = Map<string, string>;
async function output(entry: string, options: Partial<BuildOptions>): Promise<Output> {
  const result = await build({ entryPoints: [entry], ...HASHED, ...options });
  expect(result.errors).toEqual([]);
  return new Map(
    result
      .outputFiles!.filter(({ path }) => !path.endsWith('.map'))
      .map(({ path, text }) => [path.split('/').pop()!, text]),
  );
}
const nameOf = (files: Output, text: string) =>
  [...files].find(([, contents]) => contents.includes(text))?.[0];

/** Names that stand for another content than before. */
const reused = (before: Output, after: Output) =>
  [...before].filter(([name, text]) => after.has(name) && after.get(name) !== text).map(([n]) => n);

/** Changes one file, and says which of `texts` are in a file with a new name afterwards. */
async function renamedBy(
  dir: string,
  entry: string,
  edit: [file: string, from: string, to: string],
  options: Partial<BuildOptions>,
  texts: string[],
) {
  const before = await output(join(dir, entry), options);
  const path = join(dir, edit[0]);
  const source = readFileSync(path, 'utf8');
  expect(source).toContain(edit[1]);
  writeFileSync(path, source.replace(edit[1], edit[2]));
  try {
    const after = await output(join(dir, entry), options);
    expect(reused(before, after)).toEqual([]);
    return texts.filter((text) => {
      expect(nameOf(before, text)).toBeDefined();
      return nameOf(before, text) !== nameOf(after, text);
    });
  } finally {
    writeFileSync(path, source);
  }
}

describe('hash in the name of a split file', () => {
  beforeAll(() => init());
  afterAll(() => close());

  const SCRIPTS = ['MAIN_FILE', 'A_FILE', 'B_FILE', 'C_FILE', 'ONE_FILE', 'TWO_FILE'];
  const variants: Partial<BuildOptions>[] = [
    { format: 'esm' },
    { format: 'esm', minify: true, sourcemap: true },
    { format: 'esm', publicPath: 'https://cdn.example/x/' },
    { format: 'cjs' },
    { format: 'iife' },
    { format: 'umd', globalName: 'lib', minify: true },
  ];
  for (const options of variants) {
    test(`changes with the files that can be reached: ${JSON.stringify(options)}`, async () => {
      const { dir, cleanup } = await createFixture(FILES);
      try {
        const after = (...edit: [string, string, string]) =>
          renamedBy(dir, 'main.js', edit, options, SCRIPTS);
        // A lazy page: whoever imports it, but neither its neighbours nor what it imports.
        expect(await after('a.js', 'A_FILE', 'A_FILE 2')).toEqual(['MAIN_FILE', 'A_FILE']);
        // A shared file, across two steps.
        expect(await after('one.js', 'ONE_FILE', 'ONE_FILE 2')).toEqual([
          'MAIN_FILE',
          'A_FILE',
          'B_FILE',
          'ONE_FILE',
        ]);
        // The entry: nobody imports it.
        expect(await after('main.js', 'MAIN_FILE', 'MAIN_FILE 2')).toEqual(['MAIN_FILE']);
        // An image, whose own name is in the page that uses it.
        expect(await after('logo.svg', 'LOGO_FILE', 'LOGO_FILE 2')).toEqual([
          'MAIN_FILE',
          'C_FILE',
        ]);
      } finally {
        await cleanup();
      }
    });
  }

  test('two pages that change places give the entry a new name', async () => {
    const { dir, cleanup } = await createFixture({
      'main.js': `export const pages = [() => import('./a.js'), () => import('./b.js')]; console.log('MAIN_FILE');`,
      'a.js': `export default 'A_FILE';`,
      'b.js': `export default 'B_FILE';`,
    });
    try {
      // The names consist of the hash only, so the entry has the same text apart from them.
      const options = { format: 'esm', entryNames: '[hash]', chunkNames: '[hash]' } as const;
      const [from, to] = [
        ['a', 'b'],
        ['b', 'a'],
      ].map(([x, y]) => `import('./${x}.js'), () => import('./${y}.js')`);
      const texts = ['MAIN_FILE', 'A_FILE', 'B_FILE'];
      expect(await renamedBy(dir, 'main.js', ['main.js', from, to], options, texts)).toEqual([
        'MAIN_FILE',
      ]);
    } finally {
      await cleanup();
    }
  });

  test('a circle is renamed as a whole, a page beside it is not', async () => {
    const { dir, cleanup } = await createFixture({
      'main.js': `export const app = ['MAIN_FILE']; export const x = () => import('./x.js'); export const y = () => import('./y.js');`,
      'x.js': `import { app } from './main.js'; export default ['X_FILE', app];`,
      'y.js': `export default 'Y_FILE';`,
    });
    try {
      const texts = ['MAIN_FILE', 'X_FILE', 'Y_FILE'];
      const after = (file: string, text: string) =>
        renamedBy(dir, 'main.js', [file, text, `${text} 2`], { format: 'esm' }, texts);
      expect(await after('x.js', 'X_FILE')).toEqual(['MAIN_FILE', 'X_FILE']);
      expect(await after('main.js', 'MAIN_FILE')).toEqual(['MAIN_FILE', 'X_FILE']);
      expect(await after('y.js', 'Y_FILE')).toEqual(['MAIN_FILE', 'X_FILE', 'Y_FILE']);
    } finally {
      await cleanup();
    }
  });

  test('a worker passes the changes of its own files on', async () => {
    const { dir, cleanup } = await createFixture({
      'main.js': `export const page = () => import('./page.js'); console.log('MAIN_FILE');`,
      'page.js': `export default () => new Worker(new URL('./work.js', import.meta.url), { type: 'module' }); console.log('PAGE_FILE');`,
      'work.js': `import { task } from './task.js'; postMessage(['WORK_FILE', task]);`,
      'task.js': `export const task = 'TASK_FILE';`,
    });
    try {
      const texts = ['MAIN_FILE', 'PAGE_FILE', 'WORK_FILE'];
      const edit: [string, string, string] = ['task.js', 'TASK_FILE', 'TASK_FILE 2'];
      expect(await renamedBy(dir, 'main.js', edit, { format: 'esm' }, texts)).toEqual(texts);
    } finally {
      await cleanup();
    }
  });

  test('a federation entry changes with the modules and the options of its container', async () => {
    const config = (expose: string) =>
      JSON.stringify({ mf: { name: 'app', exposes: { [expose]: './Widget.js' } } });
    const { dir, cleanup } = await createFixture({
      'index.js': `export const entry = 1;`,
      'Widget.js': `export default 'WIDGET_FILE';`,
      'zntc.config.json': config('./Widget'),
    });
    try {
      const container = async () => {
        const args = ['--bundle', 'index.js', '--outdir', 'out', '--clean'];
        const flags = ['--format=iife', '--entry-names=[name]-[hash]'];
        const { exitCode, stderr } = await runZntcInDir(dir, [...args, ...flags], { bin: 'js' });
        expect(exitCode, stderr).toBe(0);
        const manifest = JSON.parse(readFileSync(join(dir, 'out/mf-manifest.json'), 'utf8'));
        const { name } = manifest.metaData.remoteEntry;
        expect(readFileSync(join(dir, 'out', name), 'utf8')).toContain('__zntc_mf_container');
        return name;
      };
      const names = [await container(), await container()];
      expect(names[0]).toBe(names[1]);
      writeFileSync(join(dir, 'Widget.js'), `export default 'WIDGET_FILE 2';`);
      names.push(await container());
      writeFileSync(join(dir, 'zntc.config.json'), config('./Button'));
      names.push(await container());
      expect(new Set(names).size).toBe(3);
    } finally {
      await cleanup();
    }
  });

  test('the same input gives the same names, with any number of threads', async () => {
    const { dir, cleanup } = await createFixture(FILES);
    const copy = await createFixture(FILES);
    try {
      const expected = [...(await output(join(dir, 'main.js'), { jobs: 1 }))];
      for (const jobs of [1, 2, 8])
        expect([...(await output(join(dir, 'main.js'), { jobs }))]).toEqual(expected);
      expect([...(await output(join(copy.dir, 'main.js'), {})).keys()]).toEqual(
        expected.map(([name]) => name),
      );
    } finally {
      await cleanup();
      await copy.cleanup();
    }
  });

  test('source maps and the page follow the names', async () => {
    const { dir, cleanup } = await createFixture({
      ...FILES,
      'a.js': `import { one } from './one.js'; export default ['A_FILE', one];`,
      'main.js': `import { one } from './one.js'; console.log('MAIN_FILE', one, () => import('./a.js'));`,
      'index.html': `<html><head></head><body><script type="module" src="/main.js"></script></body></html>`,
    });
    try {
      const result = await build({
        entryPoints: [join(dir, 'main.js')],
        ...HASHED,
        sourcemap: true,
      });
      for (const { path, text } of result.outputFiles!.filter((file) =>
        file.path.endsWith('.js'),
      )) {
        const name = path.split('/').pop()!;
        expect(text).toContain(`sourceMappingURL=${name}.map`);
        const map = result.outputFiles!.find((file) => file.path.endsWith(`${name}.map`));
        expect(JSON.parse(map!.text).file).toBe(name);
      }

      const page = async () => {
        const { exitCode, stderr } = await runZntcInDir(dir, ['build', '.', '--clean'], {
          bin: 'js',
        });
        expect(exitCode, stderr).toBe(0);
        const html = readFileSync(join(dir, 'dist/index.html'), 'utf8');
        const names = [...html.matchAll(/(?:src|href)="\/([^"]+\.js)"/g)].map((match) => match[1]);
        // The entry, and the shared file that it needs at once.
        expect(names).toHaveLength(2);
        for (const name of names) readFileSync(join(dir, 'dist', name));
        return names.sort();
      };
      const before = await page();
      writeFileSync(join(dir, 'one.js'), `export const one = ['ONE_FILE 2'];`);
      const after = await page();
      expect(after.filter((name) => before.includes(name))).toEqual([]);
    } finally {
      await cleanup();
    }
  });
});
