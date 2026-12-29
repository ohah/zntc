// A build with the disk cache reads a file in one of two ways: with the parser when the cache has
// nothing, and from the cache when it has. Both have to give the same bundle as a build without it.
// Otherwise a module runs in one build and is missing in the next.
//
// The cache is off in a program that was built with uncommitted changes, so these tests need one that
// was built from a commit.
import { expect, test } from 'bun:test';
import { readdir, readFile, stat, symlink, utimes, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { type BuildOptions, build } from '@zntc/core';
import { createFixture, runNode } from './helpers';

/** A source map with a line for each line of the code, so that a difference can be read. */
function mapAsComment(text: string) {
  const { mappings, ...rest } = JSON.parse(text);
  return [JSON.stringify(rest), ...mappings.split(';')].map((line) => `// ${line}`).join('\n');
}

/** The code and the map of a build without the cache, of the one that fills it and of the one that reads it. */
async function buildThreeTimes(dir: string, options: BuildOptions) {
  const cacheDir = join(dir, 'cache');
  const codes: string[] = [];
  for (const cache of [{}, { diskCache: true, cacheDir }, { diskCache: true, cacheDir }]) {
    const result = await build({
      sourcemap: true,
      sourcemapMode: 'external',
      ...options,
      ...cache,
      write: false,
      logLevel: 'silent',
    });
    expect(result.errors).toEqual([]);
    codes.push(
      result
        .outputFiles!.map(
          ({ path, text }) => `// ${path}\n${path.endsWith('.map') ? mapAsComment(text) : text}`,
        )
        .join('\n'),
    );
  }
  const written = await readdir(cacheDir, { recursive: true }).catch(() => []);
  expect(written.length, 'nothing in the cache: build the program from a commit').toBeGreaterThan(
    0,
  );
  return codes;
}

const forms: [
  name: string,
  code: string,
  runs: { ts: boolean; verbatim: boolean; flow: boolean },
][] = [
  // Only types: TypeScript drops the import, and with verbatimModuleSyntax it keeps what is
  // written. Flow always drops it.
  ['one type', "import { type A } from './t';", { ts: false, verbatim: true, flow: false }],
  [
    'two types',
    "import { type A, type B } from './t';",
    { ts: false, verbatim: true, flow: false },
  ],
  ['import type', "import type { A } from './t';", { ts: false, verbatim: false, flow: false }],
  [
    'a type and a value',
    "import { type A, value } from './t'; value();",
    { ts: true, verbatim: true, flow: true },
  ],
  ['no names', "import {} from './t';", { ts: true, verbatim: true, flow: true }],
  ['bare', "import './t';", { ts: true, verbatim: true, flow: true }],
  [
    'a value that is not used',
    "import { value } from './t';",
    { ts: false, verbatim: true, flow: true },
  ],
];

for (const language of ['ts', 'verbatim', 'flow'] as const) {
  for (const minify of [false, true]) {
    test.each(forms)(`${language}${minify ? ', minified' : ''}: %s`, async (_, code, runs) => {
      const extension = language === 'flow' ? 'js' : 'ts';
      const pragma = language === 'flow' ? '/** @flow */\n' : '';
      const fixture = await createFixture({
        [`entry.${extension}`]: `${pragma}${code}\nconsole.log('entry');\n`,
        [`t.${extension}`]: `${pragma}console.log('t');\nexport type A = number;\nexport type B = string;\nexport function value() {}\n`,
      });
      try {
        const [without, cold, warm] = await buildThreeTimes(fixture.dir, {
          entryPoints: [join(fixture.dir, `entry.${extension}`)],
          platform: 'node',
          format: 'cjs',
          minify,
          flow: language === 'flow',
          verbatimModuleSyntax: language === 'verbatim',
        });
        expect(cold).toBe(without);
        expect(warm).toBe(without);
        await Bun.write(join(fixture.dir, 'out.cjs'), warm);
        const { stdout } = await runNode(join(fixture.dir, 'out.cjs'));
        expect(stdout.trim()).toBe(runs[language] ? 't\nentry' : 'entry');
      } finally {
        await fixture.cleanup();
      }
    });
  }
}

// The parser took `export` in a namespace for an export of the file, and the bundle got helpers for
// modules that nothing calls.
test('React Native: a namespace does not make a script a module', async () => {
  const fixture = await createFixture({
    'entry.ts': 'namespace N { export const five = 5; }\nconsole.log(N.five);\n',
  });
  try {
    const [without, cold, warm] = await buildThreeTimes(fixture.dir, {
      entryPoints: [join(fixture.dir, 'entry.ts')],
      platform: 'react-native',
    });
    expect(cold).toBe(without);
    expect(warm).toBe(without);
    expect(without).not.toContain('__toESM');
    await Bun.write(join(fixture.dir, 'out.js'), without);
    expect((await runNode(join(fixture.dir, 'out.js'))).stdout.trim()).toBe('5');
  } finally {
    await fixture.cleanup();
  }
});

// Only the parser knows if a file is an ES module. A file with `module.exports` that is taken for one
// has no `module`.
const kinds: [name: string, files: Record<string, string>][] = [
  [
    'Flow types and module.exports',
    { 'a.js': "// @flow\nimport type { A } from './t';\nmodule.exports = { five: 5 };\n" },
  ],
  [
    'TypeScript types and module.exports',
    { 'a.ts': "import type { A } from './t';\nmodule.exports = { five: 5 };\n" },
  ],
  ['import.meta', { 'a.js': 'if (import.meta) globalThis.five = 5;\n' }],
];
for (const platform of ['node', 'react-native'] as const) {
  test.each(kinds)(`${platform}, the kind of a file: %s`, async (_, files) => {
    const fixture = await createFixture({
      ...files,
      'entry.js': "console.log(require('./a').five ?? globalThis.five);\n",
    });
    try {
      const [without, cold, warm] = await buildThreeTimes(fixture.dir, {
        entryPoints: [join(fixture.dir, 'entry.js')],
        platform,
        format: platform === 'node' ? 'cjs' : undefined,
      });
      expect(cold).toBe(without);
      expect(warm).toBe(without);
      await Bun.write(join(fixture.dir, 'out.cjs'), warm);
      expect((await runNode(join(fixture.dir, 'out.cjs'))).stdout.trim()).toBe('5');
    } finally {
      await fixture.cleanup();
    }
  });
}

// Both files have the same text, but only one of them is an ES module for sure.
test('the same text in .js and .mjs', async () => {
  const code = 'globalThis.told = [...(globalThis.told ?? []), this === undefined];\n';
  const fixture = await createFixture({
    'a.js': code,
    'b.mjs': code,
    'entry.mjs': "import './a.js';\nimport './b.mjs';\nconsole.log(globalThis.told.join());\n",
  });
  try {
    const [without, cold, warm] = await buildThreeTimes(fixture.dir, {
      entryPoints: [join(fixture.dir, 'entry.mjs')],
      platform: 'node',
      format: 'cjs',
    });
    expect(cold).toBe(without);
    expect(warm).toBe(without);
    await Bun.write(join(fixture.dir, 'out.cjs'), warm);
    expect((await runNode(join(fixture.dir, 'out.cjs'))).stdout.trim()).toBe('false,true');
  } finally {
    await fixture.cleanup();
  }
});

// The parser did not count the lines of these comments, and the source map was wrong without the cache.
test('comments over several lines', async () => {
  const fixture = await createFixture({
    'entry.jsx':
      "// @flow\n/*::\ntype A = 1;\n*/\nconst h = () => 5;\nconsole.log(\n  <a\n    /* 1\n       2 */\n    b='3'\n  />,\n);\n",
  });
  try {
    const [without, cold, warm] = await buildThreeTimes(fixture.dir, {
      entryPoints: [join(fixture.dir, 'entry.jsx')],
      platform: 'node',
      jsx: 'classic',
      jsxFactory: 'h',
    });
    expect(cold).toBe(without);
    expect(warm).toBe(without);
  } finally {
    await fixture.cleanup();
  }
});

const packages: [name: string, code: string][] = [
  [
    'vue',
    "import { createApp, h, ref } from 'vue'; console.log(createApp({ render: () => h('p', ref(1).value) }) !== null);",
  ],
  ['svelte', "import { get, writable } from 'svelte/store'; console.log(get(writable(3)));"],
  [
    '@emotion/react',
    "import { css, jsx } from '@emotion/react'; console.log(typeof jsx, css`color: red`.name);",
  ],
  [
    'stylis and react-is',
    "import { compile, serialize, stringify } from 'stylis'; import * as is from 'react-is'; console.log(serialize(compile('a{b:c}'), stringify), Object.keys(is).length);",
  ],
];
const optionSets: [name: string, options: BuildOptions][] = [
  ['minified', { minify: true, format: 'esm' }],
  ['ES5', { target: 'es5', format: 'cjs' }],
  ['ES2017, minified', { target: 'es2017', minify: true, format: 'esm' }],
  ['development', { devMode: true, format: 'esm' }],
  ['split', { splitting: true, format: 'esm', outdir: 'out' }],
];
for (const [name, code] of packages) {
  test.each(optionSets)(
    `${name}: %s`,
    async (_, options) => {
      const fixture = await createFixture({ 'entry.js': code });
      try {
        await symlink(
          join(import.meta.dir, '../node_modules'),
          join(fixture.dir, 'node_modules'),
          'junction',
        );
        const [without, cold, warm] = await buildThreeTimes(fixture.dir, {
          entryPoints: [join(fixture.dir, 'entry.js')],
          platform: 'node',
          ...options,
        });
        expect(cold).toBe(without);
        expect(warm).toBe(without);
      } finally {
        await fixture.cleanup();
      }
    },
    30_000,
  );
}

test('small module packs survive racing writers and recover only the damaged pack', async () => {
  const files: Record<string, string> = {};
  const imports = Array.from({ length: 260 }, (_, i) => {
    files[`m${i}.js`] = `console.log("module ${i}");`;
    return `import "./m${i}.js";`;
  });
  files['entry.js'] = imports.join('\n');
  const fixture = await createFixture(files);
  try {
    const cacheDir = join(fixture.dir, 'cache');
    async function compile(cache: boolean) {
      const result = await build({
        entryPoints: [join(fixture.dir, 'entry.js')],
        ...(cache ? { diskCache: true, cacheDir } : {}),
        sourcemap: true,
        sourcemapMode: 'external',
        write: false,
        logLevel: 'silent',
      });
      expect(result.errors).toEqual([]);
      return result.outputFiles!.map(({ path, text }) => [path, text]);
    }
    const reference = await compile(false);
    expect(reference.length).toBeGreaterThan(1);
    expect(await Promise.all([compile(true), compile(true)])).toEqual([reference, reference]);
    expect(await compile(true)).toEqual(reference);
    const packs = (await readdir(cacheDir, { recursive: true }))
      .filter((name) => /modules-v1-[a-f0-9]{2}$/.test(name))
      .map((name) => join(cacheDir, name));
    expect(packs.length).toBeGreaterThan(1);
    expect(packs.length).toBeLessThan(imports.length);
    const damaged = packs[0]!;
    const data = await readFile(damaged);
    data[data.length - 1] ^= 1;
    await writeFile(damaged, data);
    // Set old timestamps explicitly so this also checks filesystems with coarse clocks.
    for (const path of packs) await utimes(path, 10, 10);
    expect(await compile(true)).toEqual(reference);
    expect((await stat(damaged)).mtimeMs).toBeGreaterThan(10000);
    expect(await compile(true)).toEqual(reference);
    for (const path of packs.slice(1)) expect((await stat(path)).mtimeMs).toBe(10000);
  } finally {
    await fixture.cleanup();
  }
});

test('a warm source index follows edits with identical size and mtime and repairs damaged rows', async () => {
  const fixture = await createFixture({
    'entry.js': "import value from './value.js'; console.log(value);",
    'value.js': "export default 'aaa';",
  });
  try {
    const entry = join(fixture.dir, 'entry.js');
    const file = join(fixture.dir, 'value.js');
    const cacheDir = join(fixture.dir, 'cache');
    async function compare(value: string) {
      const [without, first, warm] = await buildThreeTimes(fixture.dir, {
        entryPoints: [entry],
      });
      expect(without).toContain(value);
      expect(first).toBe(without);
      expect(warm).toBe(without);
    }

    await utimes(file, 10, 10);
    await compare('aaa');
    await writeFile(file, "export default 'bbb';");
    await utimes(file, 10, 10);
    await compare('bbb');
    // Volumes without write generations use the regular disk read path.
    const indexes = (await readdir(cacheDir, { recursive: true }))
      .filter((name) => /sources-v1-[a-f0-9]{2}$/.test(name))
      .map((name) => join(cacheDir, name));
    for (const index of indexes) await writeFile(index, 'truncated');
    await compare('bbb');
    for (const index of indexes) expect((await stat(index)).size).toBeGreaterThan(9);

    await writeFile(file, 'export default = ;');
    const result = await build({
      entryPoints: [entry],
      diskCache: true,
      cacheDir,
      write: false,
      logLevel: 'silent',
    });
    expect(result.errors.map((error) => error.code)).toContain('parse_error');
  } finally {
    await fixture.cleanup();
  }
});
