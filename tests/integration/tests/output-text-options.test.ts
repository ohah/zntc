/// --ascii-only and --quotes cover the whole output and do not change what it does.
import { afterEach, describe, expect, test } from 'bun:test';
import { readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runNode, runZntcInDir } from './helpers';
import { decodeMappings, lookupMapping } from './sourcemap-helpers';

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

// No double quote is part of a text, so none may be left by --quotes=single.
const files = {
  'entry.js': [
    "import { 값, '이름 있는' as named } from './모듈.js';",
    "import common from './공통.cjs';",
    "import text from './글.txt';",
    "import data from './자료.json';",
    "const 변수 = '한글😀';",
    "const o = { 키: 1, '문자 키': 2, 메서드() { return this.키; }, 변수 };",
    'class 클래스 { #비공개 = 5; get 값() { return this.#비공개; } static 이름() { return super.toString().length > 0; } }',
    'const 𠮷 = { 𠮷: 1 };',
    'console.log(변수, o, o.메서드(), new 클래스().값, 클래스.이름(), `앞${변수}뒤😀`, 𠮷.𠮷);',
    "console.log(/^한[가-힣]+😀\\/é$/u.test('한글😀/é'), '가가'.match(/(?<이름>가)\\k<이름>/).groups.이름, /\\한/.test('한'));",
    "console.log('\\한', 'it\\'s', '한\\\n글', 값, named, common.값, text, data.키);",
    "import('./늦게.js').then((m) => { console.log(m.늦음); m.던짐(); }).catch((e) => console.log(e.message));",
    "export { 변수 as 내보냄, 변수 as '문자 이름' };",
  ].join('\n'),
  '모듈.js': "export const 값 = [1].length;\nconst z = '이름';\nexport { z as '이름 있는' };\n",
  '공통.cjs': "exports.값 = '씨';\n",
  '글.txt': '글 é',
  '자료.json': '{"키":"값😀"}',
  '늦게.js':
    "export const 늦음 = '늦음';\nexport function 던짐() { const 긴글 = '한국어 문장'; throw new Error('에러' + 긴글); }\n",
};

const layouts: [name: string, args: string[]][] = [
  ['esm', ['--format=esm']],
  ['esm, minified', ['--format=esm', '--minify-whitespace', '--minify-syntax']],
  ['cjs', ['--format=cjs']],
  ['iife', ['--format=iife', '--global-name=전역']],
  ['umd', ['--format=umd', '--global-name=전역']],
  ['splitting esm', ['--format=esm', '--splitting']],
  ['splitting cjs', ['--format=cjs', '--splitting']],
  ['splitting iife', ['--format=iife', '--splitting']],
  ['preserve-modules esm', ['--format=esm', '--preserve-modules']],
  ['preserve-modules cjs', ['--format=cjs', '--preserve-modules']],
];

/** Bundles into a new directory, runs the entry, and returns the text of all files. */
async function build(dir: string, layout: string[], args: string[]) {
  const out = join(dir, 'out');
  rmSync(out, { recursive: true, force: true });
  const extension = layout[0] === '--format=esm' ? '.mjs' : '.cjs';
  const single = layout.every((arg) => arg !== '--splitting' && arg !== '--preserve-modules');
  const result = await runZntcInDir(dir, [
    '--bundle',
    'entry.js',
    '--platform=node',
    '--loader:.txt=text',
    '--sourcemap',
    ...layout,
    ...args,
    ...(single
      ? ['-o', `out/entry${extension}`]
      : ['--outdir', 'out', `--out-extension:.js=${extension}`]),
  ]);
  expect(result.exitCode, result.stderr).toBe(0);
  expect(result.stderr).not.toContain('were not applied');
  const texts = readdirSync(out)
    .filter((name) => name.endsWith(extension))
    .map((name) => readFileSync(join(out, name), 'utf8'));
  const run = await runNode(join(out, `entry${extension}`));
  expect(run.stderr).toBe('');
  return { texts, stdout: run.stdout, entry: join(out, `entry${extension}`) };
}

describe.each(layouts)('%s', (_, layout) => {
  test('ascii only, single quotes, and both', async () => {
    let entry = files['entry.js'];
    // How chunks share JSON and how Node loads the chunks of a classic script are other subjects.
    if (
      layout.length > 1 &&
      !layout[1].startsWith('--minify') &&
      !layout[1].startsWith('--global')
    ) {
      entry = entry.replace("import data from './자료.json';", "const data = { 키: '값😀' };");
    }
    const lazy = !(layout.includes('--splitting') && layout.includes('--format=iife'));
    if (!lazy) entry = entry.replace(/\nimport\('.*/, '');
    const fx = await createFixture({ ...files, 'entry.js': entry });
    cleanup = fx.cleanup;
    const { stdout } = await build(fx.dir, layout, []);
    expect(stdout).toContain("한 it's 한글 1 이름 씨 글 é 값😀");
    if (lazy) expect(stdout).toContain('에러한국어 문장');
    for (const args of [
      ['--ascii-only'],
      ['--quotes=single'],
      ['--ascii-only', '--quotes=single'],
      ['--quotes=preserve'],
      ['--ascii-only', '--charset=utf8'],
    ]) {
      const result = await build(fx.dir, layout, args);
      expect(result.stdout, args.join(' ')).toBe(stdout);
      for (const text of result.texts) {
        if (args[0] === '--ascii-only' && args[1] !== '--charset=utf8') {
          expect(text.match(/\P{ASCII}.*/u)?.[0]).toBeUndefined();
        }
        if (args.includes('--quotes=single')) expect(text.match(/.*".*/)?.[0]).toBeUndefined();
      }
      if (args[1] === '--charset=utf8') expect(result.texts.join()).toContain('한글😀');
    }
  });
});

test('ES5 output is ASCII too', async () => {
  const fx = await createFixture({
    'entry.js':
      "class 가 { get 값() { return `${'é'}😀`; } }\nfor (const 나 of [1]) console.log(new 가().값, 나);\n",
  });
  cleanup = fx.cleanup;
  const layout = ['--format=cjs', '--target=es5'];
  const { texts, stdout } = await build(fx.dir, layout, ['--ascii-only', '--quotes=single']);
  expect(stdout).toBe('é😀 1');
  expect(texts[0]).not.toMatch(/\P{ASCII}/u);
  expect(texts[0]).not.toContain('\\u{');
});

test('what a tag reads from its template stays', async () => {
  const fx = await createFixture({
    'entry.js': 'console.log(String.raw`한${"é"}\\u0041`, `한`);\n',
  });
  cleanup = fx.cleanup;
  const { texts, stdout } = await build(fx.dir, ['--format=esm'], ['--ascii-only']);
  expect(texts[0]).toContain('String.raw`한${"\\u00e9"}\\u0041`, `\\ud55c`');
  expect(stdout).toBe('한é\\u0041 한');
});

test('preserve keeps the quotes of each source', async () => {
  const fx = await createFixture({
    'entry.js': "import './b.js';\nconsole.log('single', \"double\");\n",
    'b.js': 'console.log(\'b"\', "b\'");\n',
  });
  cleanup = fx.cleanup;
  const { texts } = await build(fx.dir, ['--format=esm'], ['--quotes=preserve']);
  expect(texts[0]).toContain('console.log(\'single\', "double")');
  expect(texts[0]).toContain('console.log(\'b"\', "b\'")');
});

test('preserved JSX keeps its text and attributes', async () => {
  const fx = await createFixture({
    'entry.jsx': `console.log(<b title="é & 한" id={'한\\n"'} class='q\\'>본문 {'é'}\n  둘째 😀\n</b>);\n`,
  });
  cleanup = fx.cleanup;
  for (const args of [[], ['--ascii-only', '--quotes=single']]) {
    const bundle = await runZntcInDir(fx.dir, [
      '--bundle',
      'entry.jsx',
      '--format=esm',
      '--jsx=preserve',
      '-o',
      'out.jsx',
      ...args,
    ]);
    expect(bundle.exitCode, bundle.stderr).toBe(0);
    if (args.length > 0) {
      const text = readFileSync(join(fx.dir, 'out.jsx'), 'utf8');
      expect(text).not.toMatch(/\P{ASCII}/u);
    }
    const compiled = new Bun.Transpiler({
      loader: 'jsx',
      tsconfig: { compilerOptions: { jsx: 'react', jsxFactory: 'h' } },
    }).transformSync(readFileSync(join(fx.dir, 'out.jsx'), 'utf8'));
    writeFileSync(
      join(fx.dir, 'out.mjs'),
      `const h = (...parts) => JSON.stringify(parts);\n${compiled}`,
    );
    expect((await runNode(join(fx.dir, 'out.mjs'))).stdout).toBe(
      '["b",{"title":"é & 한","id":"한\\n\\"","class":"q\\\\"},"본문 ","é","둘째 😀"]',
    );
  }
});

test('banner, footer and licences stay as written, and positions are right', async () => {
  const fx = await createFixture({
    'entry.js':
      "/*! é */\nconst 가 = '한글😀', 나 = \"it's\"; console.log(가, 나); throw1();\n" +
      "function throw1() { try { console.log('é'); } finally { globalThis.marker?.('é', 가); } }\n",
  });
  cleanup = fx.cleanup;
  for (const layout of [
    ['--format=esm'],
    ['--format=esm', '--minify'],
    ['--format=esm', '--splitting'],
  ]) {
    const { texts, entry } = await build(fx.dir, layout, [
      '--ascii-only',
      '--quotes=single',
      '--banner:js=/* "배너" */ if (1) {',
      '--footer:js=} /* "꼬리" */',
    ]);
    expect(texts[0]).toStartWith('/* "배너" */ if (1) {\n');
    expect(texts[0]).toContain('/*! é */\n} /* "꼬리" */');
    const lines = texts[0].split('\n');
    const mappings = decodeMappings(JSON.parse(readFileSync(`${entry}.map`, 'utf8')).mappings);
    const source = readFileSync(join(fx.dir, 'entry.js'), 'utf8').split('\n');
    const line = lines.findIndex((text) => text.includes("marker?.('"));
    const at = lines[line].indexOf("('\\u00e9',") + 1;
    const position = lookupMapping(mappings, line, at)!;
    expect(source[position.srcLine].slice(position.srcCol)).toStartWith("'é', 가)");
  }
});

test('every position keeps its text, in React Native bundles too', async () => {
  const fx = await createFixture({
    'entry.js':
      "import { 값 } from './모듈.js';\nconst c = require('./공통.cjs');\nconst 줄 = `첫\n둘 ${값}`;\n" +
      "console.log(값, c.값, 줄, 'it\\'s'); console.log('é', 값);\nexport { 값 };\n",
    '모듈.js': "const 앞 = '😀'; export const 값 = 앞 + '한' + 앞;\nconsole.log('모듈', 값);\n",
    '공통.cjs': "const 뒤 = 'ü'; exports.값 = 뒤 + '씨';\n",
  });
  cleanup = fx.cleanup;
  // The texts at which the mappings of the output point, as they are without the options.
  const places = (code: string, map: string) => {
    const lines = code.split('\n');
    return decodeMappings(JSON.parse(map).mappings).map((segments, line) =>
      segments.map(({ genCol }) =>
        lines[line]
          .slice(genCol, genCol + 60)
          .replace(/\\u([0-9a-f]{4})/g, (_, hex) => String.fromCharCode(parseInt(hex, 16)))
          .replace(/\\?['"]/g, '"')
          .slice(0, 5),
      ),
    );
  };
  for (const layout of [
    ['--format=cjs', '--platform=react-native'],
    ['--format=cjs', '--platform=react-native', '--minify'],
    ['--format=esm', '--minify'],
  ]) {
    const plain = await build(fx.dir, layout, []);
    const expected = places(plain.texts[0], readFileSync(`${plain.entry}.map`, 'utf8'));
    expect(expected.flat().length).toBeGreaterThan(20);
    expect(plain.stdout).toContain("😀한😀 ü씨 첫\n둘 😀한😀 it's\né 😀한😀");
    const { texts, stdout, entry } = await build(fx.dir, layout, [
      '--ascii-only',
      '--quotes=single',
    ]);
    expect(stdout).toBe(plain.stdout);
    expect(texts[0]).not.toMatch(/\P{ASCII}/u);
    expect(places(texts[0], readFileSync(`${entry}.map`, 'utf8'))).toEqual(expected);
  }
});
