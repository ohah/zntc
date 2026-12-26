import { afterEach, describe, expect, test } from 'bun:test';
import { readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

const LETTERS = [...'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_$'];
/** Code that came minified: every letter is a parameter of some function. */
const MINIFIED = `export const all = [${LETTERS.map((name) => `function(${name}){return ${name}+1}`).join()}];`;
const LIST = `export function longest(words) {
  let longestWord = '';
  for (const word of words) if (word.length > longestWord.length) longestWord = word;
  return longestWord;
}`;

let cleanup: (() => Promise<void>) | undefined;
afterEach(() => cleanup?.());

async function bundle(files: Record<string, string>, ...args: string[]) {
  const fixture = await createFixture(files);
  cleanup = fixture.cleanup;
  const out = join(fixture.dir, 'out');
  const built = await runZntc([
    '--bundle',
    join(fixture.dir, 'entry.js'),
    '--splitting',
    '--minify',
    '--outdir',
    out,
    ...args,
  ]);
  expect(built.exitCode, built.stderr).toBe(0);
  if (!args.includes('--format=cjs')) writeFileSync(join(out, 'package.json'), '{"type":"module"}');
  const texts = readdirSync(out)
    .filter((name) => name.endsWith('.js'))
    .map((name) => readFileSync(join(out, name), 'utf8'));
  return { texts, stdout: (await runNode(join(out, 'entry.js'))).stdout };
}

/** Parameters and variables of `longest`. */
const localsOf = (texts: string[]) => {
  const text = texts.find((each) => each.includes('.length>'))!;
  const [, parameter, variable, item] = text.match(
    /function [\w$]+\(([\w$]+)\)\{(?:let|var) ([\w$]+)="";for\((?:const|let|var) ([\w$]+) of/,
  )!;
  return [parameter, variable, item];
};

describe('names of one letter', () => {
  test('a chunk uses them when files of other chunks have them all', async () => {
    const { texts, stdout } = await bundle(
      {
        'entry.js': `import { longest } from './list.js';
          import('./minified.js').then(({ all }) => console.log(longest(['a', 'abc', 'ab']), all[3](1)));`,
        'list.js': LIST,
        'minified.js': MINIFIED,
      },
      '--format=esm',
    );
    expect(stdout).toBe('abc 2');
    expect(localsOf(texts).join('')).toHaveLength(3);
  });

  for (const format of ['esm', 'cjs', 'iife'])
    test(`one ${format} file uses them when another module has them all`, async () => {
      const { texts, stdout } = await bundle(
        {
          'entry.js': `import { longest } from './list.js';
            import { all } from './minified.js';
            console.log(longest(['a', 'abc', 'ab']), all.map((each) => each(1)).join(''));`,
          'list.js': LIST,
          'minified.js': MINIFIED,
        },
        `--format=${format}`,
      );
      expect(stdout).toBe(`abc ${'2'.repeat(LETTERS.length)}`);
      expect(localsOf(texts).join('')).toHaveLength(3);
    });

  test('they are free when a file only uses them for its imports', async () => {
    const { texts, stdout } = await bundle(
      {
        'entry.js': `import { longest } from './list.js';
          import { ${LETTERS.map((name, index) => `value${index} as ${name}`).join()} } from './values.js';
          console.log(longest(['a', 'abc', 'ab']), ${LETTERS.join('+')});`,
        'list.js': LIST,
        'values.js': LETTERS.map((_, index) => `export let value${index} = ${index};`).join('\n'),
      },
      '--format=esm',
    );
    expect(stdout).toBe(`abc ${(LETTERS.length * (LETTERS.length - 1)) / 2}`);
    expect(localsOf(texts).join('')).toHaveLength(3);
  });

  test('the exports object of a module is left out when only a variable has its name', async () => {
    const locals = Array.from({ length: 120 }, (_, index) => `local${index}`);
    const fixture = await createFixture({
      'entry.js': `import('./library.js').then((library) => console.log(library.run(1)));`,
      // Its variables have as many names as the file needs outside of functions.
      'library.js': `import { used } from './values.js';
        export function run(${locals.map((name, index) => `${name} = ${index}`).join()}) {
          return used + (${locals.join('+')});
        }`,
      'values.js': "export const used = String('sum ');",
    });
    cleanup = fixture.cleanup;
    const out = join(fixture.dir, 'out.mjs');
    const entry = join(fixture.dir, 'entry.js');
    const built = await runZntc(['--bundle', entry, '--format=esm', '--minify', '-o', out]);
    expect(built.exitCode, built.stderr).toBe(0);
    expect((await runNode(out)).stdout).toBe(`sum ${1 + (119 * 120) / 2}`);
    expect(readFileSync(out, 'utf8')).not.toMatch(/\bused\b/);
  });

  // The function keeps the names of its variables, so the ones around it have to avoid them.
  const frozen = [...LETTERS, 'ee', 'te', 'ne', 're'];
  for (const [name, body] of [
    ['direct eval', "eval('e+t+ee')"],
    ['with', '(function () { with ({ e: 3 }) return e + t + ee })()'],
  ])
    // A module is strict code, where `with` is an error.
    for (const wrapped of name === 'with' ? [true] : [false, true])
      test(`${name} keeps its variables apart from the names of the file${wrapped ? ' in a CommonJS module' : ''}`, async () => {
        const source = `function outside() { return 'outside' }
          function second() { return 'second' }
          ${wrapped ? 'exports.read =' : 'export'} function read() {
            var ${frozen.map((each, index) => `${each}=${index}`).join()};
            return [${body}, outside(), second(), ${frozen.length}];
          }`;
        const { stdout } = await bundle(
          {
            'entry.js': `import { read } from './read.${wrapped ? 'cjs' : 'js'}'; console.log(read().join());`,
            [`read.${wrapped ? 'cjs' : 'js'}`]: source,
          },
          '--format=cjs',
        );
        const sum = (name === 'with' ? 3 : 4) + 19 + LETTERS.length;
        expect(stdout).toBe(`${sum},outside,second,${frozen.length}`);
      });
});
