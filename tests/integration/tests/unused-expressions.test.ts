import { describe, expect, test } from 'bun:test';
import { spawnSync } from 'bun';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runZntc } from './helpers';

// "effect(name)" writes the name down and returns an object. Nobody uses the value of any of these
// expressions, so a bundler may leave one out, but only if nothing happens in it.
const kept = [
  'effect("a")',
  '(effect("a"))',
  // Reading a member of what a call returns still calls it.
  'effect("a").x',
  '(effect("a")).x',
  'effect("a")["x"]',
  'effect("a")?.x',
  'effect("a").x.y',
  'effect?.("a").x',
  'known[effect("a")]',
  'known?.[effect("a")]',
  'known[`${effect("a")}`]',
  // The same in every other place.
  'effect("a") + 1',
  '-effect("a")',
  'typeof effect("a")',
  'void effect("a")',
  '!effect("a")',
  '"x" in effect("a")',
  'known.a instanceof effect("a").constructor',
  'known.a ? effect("a") : 1',
  'known.a && effect("a")',
  'known.b ?? effect("a")',
  '[effect("a")]',
  '[...[effect("a")]]',
  '[...known.list]',
  '({ x: effect("a") })',
  '({ [effect("a").x]: 1 })',
  '({ ...effect("a") })',
  '({ ...{ get x() { return effect("a"); } } })',
  '({ get x() { return effect("a"); } }).x',
  '`${effect("a").x}`',
  '`${{ toString() { effect("a"); return ""; } }}`',
  'known.tag`x`',
  '(1, effect("a"))',
  'new Set([effect("a")])',
  'new Date(effect("a").x)',
  'new known.Box("a")',
  'class { static x = effect("a").x; }',
  'class { static { effect("a"); } }',
  'class { [effect("a").x]() {} }',
  'class extends effect("a").Base {}',
  'delete known.gone',
  'effect("a") as any',
  '(effect("a") as any).x',
  'effect("a")!',
  'effect("a").x satisfies unknown',
  // The mark speaks about the call, not about its arguments.
  '/* @__PURE__ */ known.make(effect("a"))',
  '/* @__PURE__ */ known.make(effect("a").x)',
  '/* @__PURE__ */ known.make({ x: [effect("a")] })',
  '/* @__PURE__ */ known.make(...known.list)',
  '/* @__PURE__ */ known.make(effect("a"))("b")',
  '/* @__PURE__ */ known[effect("a")]("b")',
  '/* @__PURE__ */ new known.Box("b", effect("a"))',
  // It does not reach into these.
  '/* @__PURE__ */ (1, effect("a"))',
  '/* @__PURE__ */ (effect("a")).x',
  '/* @__PURE__ */ (known.a ? effect("a") : 1)',
];

// For ES5 these call a helper, and that one is not known to be harmless.
const withHelper = [
  '/* @__PURE__ */ effect({ ...known }, [...[1, 2]])',
  '/* @__PURE__ */ effect(`a ${known.a}`)',
];

const dropped = [
  '1',
  '"text"',
  '`text`',
  '`text ${known.a} and ${1 + 1}`',
  'known',
  'known.a',
  'known.a.b',
  'known["a"]',
  'known[known.a]',
  'import.meta.url',
  '[this, known.a, [1]]',
  '[...[1, known.a], ..."text"]',
  '({ a: 1, ["b"]: known.a, ...known })',
  '({ get x() { return effect("a"); }, y() { effect("a"); } })',
  'known.a ? 1 : known.b',
  'known.a instanceof Object',
  '(1, known.a)',
  '() => effect("a")',
  'function () { effect("a"); }',
  'class { x = effect("a"); y() { effect("a"); } static z = 1; }',
  'new Map([["a", 1]])',
  'class extends known.Box {}',
  'class extends EventTarget { x = effect("a"); }',
  'new Date(0)',
  // Types say nothing at run time.
  '{ a: 1 } as const',
  '[1, 2] as const',
  '{ a: 1 } satisfies object',
  'known!',
  'known!.a as string',
  // Marked calls.
  '/* @__PURE__ */ effect("a")',
  '/* @__PURE__ */ effect("a") as any',
  '/* @__PURE__ */ effect("a")!',
  ...withHelper,
  '/* @__PURE__ */ new known.Box("a")',
  '/* @__PURE__ */ known.chain("a").chain("b")',
  '/* @__PURE__ */ known.make("a")("b")',
  '/* @__PURE__ */ new known.Box("a").chain("b")',
  '/* @__PURE__ */ (0, known.make)("a")',
  // A call that stands alone in parentheses, as in a class for ES5.
  '/* @__PURE__ */ (effect("a"))',
  '/* @__PURE__ */ ((effect("a")))',
  '/* @__PURE__ */ (effect("a") as any)',
  '/* @__PURE__ */ (new known.Box("a"))',
  '/* @__PURE__ */ (known.chain("a").chain("b"))',
  '/* @__PURE__ */ (function () { effect("a"); }())',
  '/* @__PURE__ */ (function () { effect("a"); })()',
  '/* @__PURE__ */ (() => { effect("a"); })()',
  '[/* @__PURE__ */ (effect("a"))]',
];

const effects = `
export const log: string[] = [];
export const effect = (name: string): any => {
  log.push(name);
  return { x: { y: 1 }, name, Base: class {}, toString: () => 'make' };
};
const chain = (name: string): any => (log.push(name), { chain });
export const known: any = {
  a: { b: 1 },
  b: null,
  chain,
  tag: () => effect('a'),
  make: (...names: any[]) => (log.push('made'), known.make),
  Box: class { constructor(name: string) { log.push(name); return { chain } as any; } },
  get list() { return { *[Symbol.iterator]() { log.push('a'); } }; },
};
Object.defineProperty(known, 'gone', { get: () => 1, configurable: true });
`;

describe('an expression whose value nobody uses', () => {
  const all = [...kept, ...dropped];
  const files: Record<string, string> = {
    'package.json': '{"type":"module"}',
    'effects.ts': effects,
    'entry.ts': all
      .map((_, i) => `import { live as live${i} } from './case${i}.ts';`)
      .concat(
        "import { log, known } from './effects.ts';",
        // Each case starts with a mark of its own in the log.
        `[${all.map((_, i) => `live${i}`)}].forEach((live) => live());`,
        "log.push('gone' in known ? 'has gone' : 'no gone');",
        'console.log(JSON.stringify(log));',
      )
      .join('\n'),
  };
  for (const [i, code] of all.entries())
    files[`case${i}.ts`] = [
      "import { effect, known, log } from './effects.ts';",
      `log.push('${i}:');`,
      `export const unused${i} = ${/^(function|class)/.test(code) ? `(${code})` : code};`,
      'export const live = () => [effect, known].length;',
    ].join('\n');

  const run = (file: string): string[] => {
    const { stdout, stderr } = spawnSync(['node', '--no-warnings', file]);
    const text = stdout.toString();
    if (!text.startsWith('[')) throw new Error(stderr.toString());
    return JSON.parse(text);
  };
  /** What happens in each case. */
  const byCase = (log: string[]) => {
    const found: string[][] = [];
    for (const item of log) /^\d+:$/.test(item) ? found.push([]) : found.at(-1)!.push(item);
    return found;
  };

  for (const flags of [[], ['--minify'], ['--target=es5'], ['--splitting', '--minify']]) {
    test(
      'happens as in Node, or not at all ' + flags,
      async () => {
        const { dir, cleanup } = await createFixture(files);
        try {
          const out = join(dir, 'out');
          const target = flags.includes('--splitting')
            ? ['--outdir', out]
            : ['-o', join(out, 'entry.js')];
          const args = ['--bundle', join(dir, 'entry.ts'), ...target, '--format=esm', ...flags];
          const built = await runZntc(args);
          expect(built.exitCode, built.stderr).toBe(0);
          writeFileSync(join(out, 'package.json'), '{"type":"module"}');
          const source = byCase(run(join(dir, 'entry.ts')));
          const bundle = byCase(run(join(out, 'entry.js')));
          const show = (log: string[][], from: number, to: number) =>
            log.slice(from, to).map((names, i) => [all[from + i], ...names]);
          // The marked call itself may go, also when an argument stays.
          const withoutMarked = (names: (string | undefined)[]) =>
            names.filter(
              (name) => name !== 'made' && !(names[0]!.includes('PURE') && name === 'b'),
            );
          expect(show(bundle, 0, kept.length).map(withoutMarked)).toEqual(
            show(source, 0, kept.length).map(withoutMarked),
          );
          for (const [code, ...names] of show(bundle, 0, kept.length))
            expect(code + (names.length || code!.includes('delete') ? '' : ' did nothing')).toBe(
              code!,
            );
          // The last one also has the end of the log.
          const rest = show(bundle, kept.length, all.length).map(([code, ...names]) => [
            code,
            ...names.filter((name) => !/gone/.test(name!)),
          ]);
          const es5 = flags.includes('--target=es5');
          const counts = (code?: string) => !es5 || !withHelper.includes(code!);
          expect(rest.filter(([code]) => counts(code))).toEqual(
            dropped.filter(counts).map((code) => [code]),
          );
          expect(bundle.at(-1)!.at(-1)).toBe('no gone');
          if (flags.length === 0) {
            const text = await Bun.file(join(out, 'entry.js')).text();
            const left = all.filter((_, i) => new RegExp('\\bunused' + i + '\\b').test(text));
            expect(left).toEqual(kept);
          }
        } finally {
          await cleanup();
        }
      },
      60000,
    );
  }
});

test('an unused class goes together with what it extends', async () => {
  const { dir, cleanup } = await createFixture({
    'entry.js': "import { used } from './shapes.js';\nconsole.log(used());",
    'shapes.js': [
      "import { Shape } from './shape.js';",
      'const Target = typeof EventTarget === "undefined" ? class {} : EventTarget;',
      'export class Square extends Shape { area() { return this.size ** 2; } }',
      'export class Watched extends Target {}',
      'class Local {}',
      'export class Child extends Local {}',
      "export const used = () => 'used';",
    ].join('\n'),
    'shape.js':
      "import { helper } from './helper.js';\nexport class Shape { constructor() { this.size = helper(); } }",
    'helper.js': "export const helper = () => 'HELPER';",
  });
  try {
    const out = join(dir, 'out.js');
    const built = await runZntc(['--bundle', join(dir, 'entry.js'), '-o', out, '--format=esm']);
    expect(built.exitCode, built.stderr).toBe(0);
    const text = await Bun.file(out).text();
    expect(text).not.toMatch(/class |HELPER/);
    expect(spawnSync(['node', out]).stdout.toString().trim()).toBe('used');
  } finally {
    await cleanup();
  }
});

describe('the arguments of a marked call that nobody uses', () => {
  const source = `let runs = 0;
const effect = () => (runs++, 1);
const make = (value) => value;
/* @__PURE__ */ make(effect());
/*#__PURE__*/ make(1, effect());
// @__PURE__
make(effect());
/* @__PURE__ */ make(...[effect()], effect());
/* @__PURE__ */ new Set(...[[effect()]]);
const kept = /* @__PURE__ */ make(effect());
console.log(runs, kept);`;

  for (const flags of [['--minify-syntax'], ['--minify'], ['--bundle'], ['--bundle', '--minify']]) {
    test(flags.join(' '), async () => {
      const { dir, cleanup } = await createFixture({ 'entry.mjs': source });
      try {
        const once = join(dir, 'once.mjs');
        const twice = join(dir, 'twice.mjs');
        const first = await runZntc([join(dir, 'entry.mjs'), ...flags, '-o', once]);
        expect(first.exitCode, first.stderr).toBe(0);
        // A mark that is left behind would now stand in front of effect().
        const second = await runZntc(['--bundle', '--minify', once, '-o', twice]);
        expect(second.exitCode, second.stderr).toBe(0);
        // Only the call whose value is used is left.
        const text = await Bun.file(once).text();
        if (!flags.includes('--minify')) expect(text.match(/make\(/g)?.length).toBe(1);
        for (const file of [once, twice]) {
          const run = spawnSync(['node', file]);
          expect(run.stderr.toString()).toBe('');
          expect(run.stdout.toString().trim()).toBe('7 1');
        }
      } finally {
        await cleanup();
      }
    });
  }

  test('a call that stays is marked once', async () => {
    const { dir, cleanup } = await createFixture({ 'entry.mjs': source });
    try {
      const built = await runZntc([join(dir, 'entry.mjs')]);
      expect(built.stdout).toContain('const kept = /* @__PURE__ */ make(effect());');
      expect(built.stdout.match(/__PURE__/g)?.length).toBe(6);
    } finally {
      await cleanup();
    }
  });
});
