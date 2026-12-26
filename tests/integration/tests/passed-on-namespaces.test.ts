import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import {
  buildAndRunEntries,
  createFixture,
  type OutputFormat,
  type OutputLayout,
  runNode,
  runZntc,
} from './helpers';

// `import { z } from 'zod'` gives a whole namespace a name. A program that only reads known members of
// it needs these members, not an object with all of them.
const files = {
  'package.json': '{"type":"module"}',
  'parts.js': `export const used = () => 'used';
export const unread = () => 'UNREAD';
export let count = 0;
export const add = () => { count++; };
export * as inner from './inner.js';`,
  'inner.js': `import * as core from './core.js';
export const deep = () => core.make('deep');
export const unreadDeep = () => 'UNREAD DEEP';
export let turns = 0;
export const turn = () => { turns++; };
export function self() { return typeof this?.unreadDeep; }`,
  'core.js': "export * as other from './other.js'; export const make = (value) => value;",
  'other.js': "export const more = () => 'UNREAD MORE';",
  'lib.js': `import * as z from './parts.js';
export * from './parts.js';
export { z };
export default z;`,
  'named.js': "export * as z from './parts.js';",
  'far.js': "export { z, default } from './lib.js';",
};
// Enough parameters to use up the short names.
const many = Array.from({ length: 60 }, (_, index) => `p${index}`).join(', ');
const known: Record<string, string> = {
  'many names in a function': `import { z } from './named.js'; const run = (${many}) => z.used() + ${many.replaceAll(', ', ' + ')}; console.log(run(${many.replace(/[a-z]\w*/g, '1')}));`,
  'a name of a function':
    "import { z } from './named.js'; const run = (used) => used + z.used(); console.log(run('my '));",
  'a name': "import { z } from './lib.js'; console.log(z.used());",
  'the default': "import z from './lib.js'; console.log(z.used());",
  'export * as': "import { z } from './named.js'; console.log(z.used());",
  'a name behind another file': "import { z } from './far.js'; console.log(z.used());",
  'the default behind another file':
    "import { default as q } from './far.js'; console.log(q.used());",
  'the name and the default':
    "import z, { z as same, used } from './lib.js'; console.log(z.used(), same.used(), used());",
  'a variable that changes':
    "import { z } from './lib.js'; z.add(); z.add(); console.log(z.count);",
  'in a function with the same names':
    "import z from './lib.js'; const run = (used) => used + z.used(); console.log(run('my '));",
  'a namespace inside': "import * as z from './parts.js'; console.log(z.inner.deep());",
  'a namespace inside of a name': "import { z } from './lib.js'; console.log(z.inner.deep());",
  'a namespace inside of the default': "import z from './lib.js'; console.log(z.inner.deep());",
  'a namespace inside of two others':
    "import * as all from './named.js'; console.log(all.z.inner.deep(), all.z.used());",
  'a namespace inside and a variable that changes':
    "import * as z from './parts.js'; z.inner.turn(); console.log(z.inner.turns);",
};
const whole: Record<string, string> = {
  'the keys of a namespace inside':
    "import { z } from './lib.js'; console.log(Object.keys(z.inner).sort().join());",
  'a computed member of a namespace inside':
    "import * as z from './parts.js'; const name = ['de', 'ep'].join(''); console.log(z.inner[name](), z.inner.deep());",
  'a function of a namespace inside that reads this':
    "import * as z from './parts.js'; console.log(z.inner.self(), z.inner.deep());",
  'a member that is not there':
    "import * as z from './parts.js'; console.log(typeof z.inner.nothing, z.inner.deep());",
  'a namespace inside as a value':
    "import z from './lib.js'; const list = [z.inner]; console.log(list[0].deep(), z.inner.deep());",
  'an optional call':
    "import * as z from './parts.js'; console.log(z.inner.deep?.(), z.inner?.nothing?.());",
  'many names in a function, and the object': `import { z } from './lib.js'; const run = (${many}) => z.used() + ${many.replaceAll(', ', ' + ')} + [z].length; console.log(run(${many.replace(/[a-z]\w*/g, '1')}));`,
  'the keys': "import { z } from './lib.js'; console.log(Object.keys(z).sort().join());",
  'the keys of the default': "import z from './lib.js'; console.log(Object.keys(z).sort().join());",
  'a computed member':
    "import z from './lib.js'; const name = ['us', 'ed'].join(''); console.log(z[name](), z.unread());",
  'handed to a function':
    "import { z } from './far.js'; const run = (all) => all.unread(); console.log(run(z));",
  'a namespace inside, and a parameter with the name':
    "import * as z from './parts.js'; const run = (deep) => deep + z.inner.deep(); console.log(run('my '));",
  'many names in a function, and a namespace inside': `import * as z from './parts.js'; const run = (${many}) => z.inner.deep() + ${many.replaceAll(', ', ' + ')}; console.log(run(${many.replace(/[a-z]\w*/g, '1')}));`,
  'the same object':
    "import z, { z as same } from './lib.js'; import * as all from './parts.js'; const list = [z, same, all]; console.log(list[0] === list[1], list[1] === list[2]);",
  'taken apart':
    "import z from './lib.js'; const { unread, inner } = z; console.log(unread(), inner.deep());",
  'only some reads are known':
    "import z from './lib.js'; const list = [z]; z.add(); console.log(z.count, list[0].count);",
};

describe('a namespace that another file passes on', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  const programs = Object.entries({ ...known, ...whole });
  const name = (index: number) => `program${index}.js`;
  beforeAll(async () => {
    const entries = programs.map(([, code], index) => [name(index), code]);
    fixture = await createFixture({ ...files, ...Object.fromEntries(entries) });
    for (const index of programs.keys())
      native.push((await runNode(join(fixture.dir, name(index)))).stdout);
  });
  afterAll(() => fixture.cleanup());
  // What Node prints without a build.
  const native: string[] = [];

  const text = (dir: string): string =>
    readdirSync(dir, { withFileTypes: true, recursive: true })
      .filter((item) => item.isFile() && item.name.endsWith('.js'))
      .map((item) => readFileSync(join(item.parentPath, item.name), 'utf8'))
      .join('\n');

  const forms: [OutputLayout, OutputFormat, ...string[]][] = [
    ['single', 'esm'],
    ['single', 'esm', '--minify'],
    ['single', 'esm', '--target=es5'],
    ['single', 'cjs', '--minify'],
    ['single', 'iife', '--minify', '--target=es5'],
    ['splitting', 'esm'],
    ['splitting', 'esm', '--minify'],
    ['splitting', 'cjs', '--minify'],
    ['splitting', 'cjs', '--target=es5'],
    ['splitting', 'iife'],
    ['preserve-modules', 'esm'],
    ['preserve-modules', 'esm', '--minify'],
    ['preserve-modules', 'cjs'],
  ];
  for (const [layout, format, ...args] of forms) {
    test(
      `${layout} ${format} ${args.join(' ')}`.trim(),
      async () => {
        const results: Record<string, string> = {};
        const expected: Record<string, string> = {};
        for (const [index, [title]] of programs.entries()) {
          const before = new Set(readdirSync(fixture.dir));
          const [shown] = await buildAndRunEntries(
            fixture.dir,
            [name(index)],
            [layout, format],
            args,
          );
          const out = readdirSync(fixture.dir).find((item) => !before.has(item))!;
          // Preserved files keep all their exports. In ES5 chunks a variable is written when it is set.
          const exact =
            title in known &&
            layout !== 'preserve-modules' &&
            !(layout === 'splitting' && args.includes('--target=es5'));
          const code = exact ? text(join(fixture.dir, out)) : '';
          // Without shorter names a parameter `used` hides the variable, so the object is needed.
          const object =
            !args.length && !known[title]?.includes('(used) =>') && /\bget \w+\(\)/.test(code);
          const extra = object || code.includes('UNREAD');
          results[title] = shown + (extra ? ' and what nobody reads' : '');
          expected[title] = native[index]!;
        }
        expect(results).toEqual(expected);
      },
      120_000,
    );
  }

  // `core` is only read as `core.make()` there, also when all of the file is needed.
  test.each([
    ["import * as inner from './inner.js'; console.log(Object.keys(inner).length);", '5'],
    ["import { z } from './lib.js'; const list = [z]; console.log(list[0].inner.deep());", 'deep'],
  ])('what a file reads that is needed as a whole: %s', async (code, shown) => {
    writeFileSync(join(fixture.dir, 'whole.js'), code);
    for (const args of [[], ['--minify']]) {
      const out = join(fixture.dir, 'whole.out.js');
      const built = await runZntc([
        '--bundle',
        join(fixture.dir, 'whole.js'),
        '--format=esm',
        '-o',
        out,
        ...args,
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      expect((await runNode(out)).stdout).toBe(shown);
      expect(readFileSync(out, 'utf8')).not.toContain('UNREAD MORE');
    }
  });

  test('two programs that read different members', async () => {
    const entries = ['program2.js', 'program8.js', 'program10.js', 'program20.js'];
    const expected = await Promise.all(
      entries.map(async (entry) => (await runNode(join(fixture.dir, entry))).stdout),
    );
    for (const format of ['esm', 'cjs', 'iife'] as const) {
      const shown = await buildAndRunEntries(fixture.dir, entries, ['splitting', format]);
      expect(shown, format).toEqual(expected);
    }
  });
});
