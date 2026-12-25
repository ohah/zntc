/// --legal-comments: where the licence comments of the bundled files go.
import { afterEach, describe, expect, test } from 'bun:test';
import { existsSync, readdirSync, readFileSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runNode, runZntcInDir } from './helpers';
import { decodeMappings, lookupMapping } from './sourcemap-helpers';

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

const files = {
  'entry.js': [
    '/*! entry first */',
    'import { a } from "./a.js";',
    'import c from "./c.cjs";',
    'import "./style.css";',
    '/* an ordinary comment */',
    '//! entry line',
    'console.log("entry", a(), c.c);',
    'import("./lazy.js").then((m) => console.log(m.lazy));',
    '/** entry last @preserve */',
    '',
  ].join('\n'),
  'a.js': '/*! shared */\nexport function a() {\n  /*! in a */\n  return [1].length;\n}\n',
  'c.cjs': '/*! shared */\n// @license of c\nexports.c = "c";\n',
  'lazy.js': '/*! lazy */\n/*! shared */\nexport const lazy = "lazy /*! text */";\n',
  'style.css':
    '/*! css first */\n@import "./base.css";\n.a{content:"/*! text */"}\n/*! css last */\n',
  'base.css': '/*! shared */\n.b/*! between */.c{color:red}\n/* ordinary */\n/*! shared */\n',
};
const stdout = 'entry 1 c\nlazy /*! text */';
const entryComments = ['/*! entry first */', '//! entry line', '/** entry last @preserve */'];
const cComments = ['// @license of c'];
const lazyComments = ['/*! lazy */'];
const cssComments = ['/*! shared */', '/*! between */', '/*! css first */', '/*! css last */'];
const jsComments = [
  '/*! shared */',
  '/*! in a */',
  ...cComments,
  ...lazyComments,
  ...entryComments,
];

const count = (text: string, part: string) => text.split(part).length - 1;

async function bundle(args: string[]) {
  const fx = await createFixture(files);
  cleanup = fx.cleanup;
  const build = await runZntcInDir(fx.dir, [
    '--bundle',
    'entry.js',
    '--format=esm',
    '--platform=node',
    ...args,
  ]);
  expect(build.exitCode, build.stderr).toBe(0);
  expect(build.stderr).not.toContain('legal-comments');
  return (name: string) => readFileSync(join(fx.dir, name), 'utf8');
}

describe.each([[[]], [['--minify']]])('one file %j', (extra) => {
  test('the default and eof end the file with each comment once', async () => {
    let first: string | undefined;
    for (const mode of [[], ['--legal-comments=eof']]) {
      const read = await bundle([...extra, ...mode, '-o', 'out.mjs']);
      const code = read('out.mjs');
      const end = code.slice(code.indexOf('/*! shared */'));
      expect(end.trim().split('\n').sort()).toEqual([...jsComments].sort());
      expect(code).not.toContain('ordinary');
      const css = read('entry.css');
      expect(css.trimEnd()).toEndWith(cssComments.join('\n'));
      expect(css).toContain('content:"/*! text */"');
      for (const comment of cssComments) expect(count(css, comment)).toBe(1);
      // A class and a type selector must not run into one name.
      expect(css).toContain('.b/**/.c{');
      first ??= code + css;
      expect(code + css).toBe(first);
      expect(existsSync('out.mjs.LEGAL.txt')).toBe(false);
    }
  });

  test('none drops them', async () => {
    const read = await bundle([...extra, '--legal-comments=none', '-o', 'out.mjs']);
    for (const comment of jsComments) expect(read('out.mjs')).not.toContain(comment);
    for (const comment of cssComments) expect(read('entry.css')).not.toContain(comment);
    expect(read('entry.css')).toContain('/* ordinary */');
  });

  test('inline leaves them in place', async () => {
    const read = await bundle([...extra, '--legal-comments=inline', '-o', 'out.mjs']);
    const code = read('out.mjs');
    for (const comment of jsComments.slice(1)) expect(count(code, comment)).toBe(1);
    expect(count(code, '/*! shared */')).toBe(3);
    expect(code.indexOf('/*! entry first */')).toBeLessThan(code.indexOf('//! entry line'));
    expect(code.indexOf('//! entry line')).toBeLessThan(code.indexOf('console.log("entry"'));
    const css = read('entry.css');
    expect(css.indexOf('/*! css first */')).toBeLessThan(css.indexOf('.a{'));
    expect(css.indexOf('.a{')).toBeLessThan(css.indexOf('/*! css last */'));
    expect(count(css, '/*! shared */')).toBe(2);
  });

  test('linked and external write a file of their own', async () => {
    for (const mode of ['linked', 'external']) {
      const read = await bundle([...extra, `--legal-comments=${mode}`, '-o', 'out.mjs']);
      for (const [name, comments] of [
        ['out.mjs', jsComments],
        ['entry.css', cssComments],
      ] as const) {
        const link = `/*! For license information please see ${name}.LEGAL.txt */`;
        const code = read(name);
        expect(count(code, link)).toBe(mode === 'linked' ? 1 : 0);
        for (const comment of comments) expect(code).not.toContain(comment);
        expect(read(`${name}.LEGAL.txt`).trim().split('\n').sort()).toEqual([...comments].sort());
      }
    }
  });
});

test('the output runs in every mode and format', async () => {
  const fx = await createFixture(files);
  cleanup = fx.cleanup;
  for (const mode of ['none', 'inline', 'eof', 'linked', 'external']) {
    for (const args of [
      ['--format=esm', '--out-extension:.js=.mjs'],
      ['--format=esm', '--out-extension:.js=.mjs', '--minify'],
      ['--format=cjs', '--out-extension:.js=.cjs'],
      ['--format=cjs', '--out-extension:.js=.cjs', '--minify', '--target=es2015'],
    ]) {
      for (const layout of [[], ['--splitting'], ['--preserve-modules']]) {
        rmSync(join(fx.dir, 'out'), { recursive: true, force: true });
        const build = await runZntcInDir(fx.dir, [
          '--bundle',
          'entry.js',
          '--platform=node',
          `--legal-comments=${mode}`,
          ...args,
          ...layout,
          '--external:*.css',
          ...(layout.length > 0 ? ['--outdir', 'out'] : ['-o', `out/entry${args[1].slice(-4)}`]),
        ]);
        expect(build.exitCode, build.stderr).toBe(0);
        const file = join(fx.dir, 'out', `entry${args[1].slice(-4)}`);
        const code = readFileSync(file, 'utf8');
        expect(code.includes('//! entry line')).toBe(mode === 'inline' || mode === 'eof');
        expect((await runNode(file)).stdout, [mode, ...args, ...layout].join(' ')).toBe(stdout);
      }
    }
  }
}, 120000);

test('each file of a split build gets the comments of its own modules', async () => {
  for (const mode of ['eof', 'linked']) {
    const fx = await createFixture(files);
    cleanup = fx.cleanup;
    const build = await runZntcInDir(fx.dir, [
      '--bundle',
      'entry.js',
      '--format=esm',
      '--platform=node',
      '--splitting',
      '--outdir',
      'out',
      '--entry-names=[name]-[hash]',
      '--sourcemap',
      `--legal-comments=${mode}`,
    ]);
    expect(build.exitCode, build.stderr).toBe(0);
    const read = (name: string) => readFileSync(join(fx.dir, 'out', name), 'utf8');
    const names = readdirSync(join(fx.dir, 'out'));
    for (const [pattern, comments] of [
      [/^entry-\w+\.js$/, ['/*! shared */', '/*! in a */', ...cComments, ...entryComments]],
      [/^lazy-\w+\.js$/, ['/*! lazy */', '/*! shared */']],
      [/^entry\.css$/, cssComments],
    ] as const) {
      const name = names.find((path) => pattern.test(path))!;
      const code = read(name);
      const text = mode === 'eof' ? code : read(`${name}.LEGAL.txt`);
      for (const comment of comments) expect(count(text, comment), `${name} ${comment}`).toBe(1);
      if (mode === 'linked') {
        expect(code).toContain(`/*! For license information please see ${name}.LEGAL.txt */`);
        expect(text.trim().split('\n').sort()).toEqual([...comments].sort());
      }
      // The reference to the source map stays the last line.
      if (name.endsWith('.js')) expect(code.trimEnd().split('\n').at(-1)).toStartWith('//# source');
    }
    await fx.cleanup();
  }
});

test('comments in front of a directive do not hide it', async () => {
  const fx = await createFixture({
    'entry.js': '/*! licence */\n"use client";\nexport const a = 1;\n',
  });
  cleanup = fx.cleanup;
  for (const args of [[], ['--splitting'], ['--minify']]) {
    const build = await runZntcInDir(fx.dir, [
      '--bundle',
      'entry.js',
      '--format=esm',
      '--legal-comments=inline',
      '--outdir',
      'out',
      ...args,
    ]);
    expect(build.exitCode, build.stderr).toBe(0);
    const name = readdirSync(join(fx.dir, 'out'))[0];
    expect(readFileSync(join(fx.dir, 'out', name), 'utf8')).toStartWith(
      '/*! licence */\n"use client";\n',
    );
    rmSync(join(fx.dir, 'out'), { recursive: true });
  }
});

test('inline comments do not shift the source map', async () => {
  const read = await bundle(['--legal-comments=inline', '--sourcemap', '-o', 'out.mjs']);
  const lines = read('out.mjs').split('\n');
  expect(lines).toContain('//! entry line');
  const mappings = decodeMappings(JSON.parse(read('out.mjs.map')).mappings);
  for (const [name, text] of [
    ['entry.js', 'console.log("entry"'],
    ['c.cjs', 'exports.c'],
    ['lazy.js', '"lazy /*'],
  ] as const) {
    const line = lines.findIndex((code) => code.includes(text));
    const { srcLine, srcCol } = lookupMapping(mappings, line, lines[line].indexOf(text))!;
    expect(files[name].split('\n')[srcLine].slice(srcCol)).toStartWith(text);
  }
});
