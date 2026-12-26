import { afterEach, beforeEach, describe, expect, test } from 'bun:test';
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';

import { prepareStylesheets } from './pipeline.ts';
import { type LoadedPostcss } from './postcss.ts';

const fallbackRequire = createRequire(import.meta.url);
let dir: string;

beforeEach(() => {
  dir = realpathSync(mkdtempSync(join(tmpdir(), 'zntc-pipeline-')));
});

afterEach(() => rmSync(dir, { recursive: true, force: true }));

function touch(name: string, contents: string): string {
  const path = join(dir, name);
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, contents);
  return path;
}

/** PostCSS with one plugin. */
function withPlugin(Once: (root: never, helpers: never) => void): LoadedPostcss {
  const postcss = fallbackRequire('postcss') as LoadedPostcss['postcss'];
  return { postcss, plugins: [{ postcssPlugin: 'test', Once }], options: {}, configFile: null };
}

const run = (sources: string[], postcss: LoadedPostcss | null = null) =>
  prepareStylesheets(sources, { root: dir, postcss, logLevel: 'silent', fallbackRequire });

describe('prepareStylesheets', () => {
  test('names what it makes after the source, and writes nothing', async () => {
    const sources = [
      touch('a.scss', '$c: red; .a { color: $c }'),
      touch('b.module.scss', '$c: red; .b { color: $c }'),
      touch('c.module.css', '.c { color: red }'),
    ];
    const made = await run(sources);
    expect(
      made.map(({ files }) => [...files.keys()].map((name) => name.slice(dir.length + 1))),
    ).toEqual([
      ['a.css', 'a.css.js'],
      ['b.module.css', 'b.module.zntc.css', 'b.module.css.js'],
      ['c.module.zntc.css', 'c.module.css.js'],
    ]);
    expect(made[0]!.files.get(join(dir, 'a.css.js'))).toBe('import "./a.css";\n');
    expect(made[1]!.files.get(join(dir, 'b.module.zntc.css'))).toMatch(/\.b_b__[\w-]{8} \{/);
    expect(readFileSync(sources[2]!, 'utf8')).toBe('.c { color: red }');
  });

  test('a.css beside a.scss is another stylesheet', async () => {
    const made = await run(
      [touch('a.scss', '.sass { color: red }')].concat(touch('a.css', '.css {}')).slice(0, 1),
    );
    expect([...made[0]!.files.keys()]).toEqual([
      join(dir, 'a.scss.css'),
      join(dir, 'a.scss.css.js'),
    ]);
    expect(made[0]!.files.get(join(dir, 'a.scss.css.js'))).toBe('import "./a.scss.css";\n');
  });

  test('plugins see the source at its place, whatever was made of it before', async () => {
    const seen: string[] = [];
    const postcss = withPlugin(((root: {
      source: { input: { file: string } };
      append(css: string): void;
    }) => {
      seen.push(root.source.input.file);
      root.append('.added {}');
    }) as never);
    const source = touch('a.css', '.a {}');
    for (let round = 0; round < 2; round++) {
      const [made] = await run([source], postcss);
      expect(made!.files.get(source)!.match(/added/g)).toHaveLength(1);
    }
    expect(seen).toEqual([source, source]);
  });

  test('says that only Sass is there when a plugin misses the compiled file', async () => {
    const theme = touch('theme.scss', '.t {}');
    const source = touch('a.css', '@import "./theme.css";');
    for (const message of [
      "Failed to find './theme.css'",
      `ENOENT: no such file or directory, open '${join(dir, 'theme.css')}'`,
    ]) {
      const postcss = withPlugin((() => {
        throw new Error(message);
      }) as never);
      const error = await run([source], postcss).catch((thrown: Error) => thrown);
      expect(String(error)).toContain(message);
      expect(String(error)).toContain(
        `${join(dir, 'theme.css')} does not exist, there is only ${theme}`,
      );
    }
    const other = withPlugin((() => {
      throw new Error("Failed to find './missing.css'");
    }) as never);
    expect(String(await run([source], other).catch((thrown: Error) => thrown))).not.toContain(
      'there is only',
    );
  });
});
