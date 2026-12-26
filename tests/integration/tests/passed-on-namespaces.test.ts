import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { buildAndRunEntries, createFixture, OUTPUT_LAYOUTS, runNode } from './helpers';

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
  });
  afterAll(() => fixture.cleanup());

  const text = (dir: string): string =>
    readdirSync(dir, { withFileTypes: true, recursive: true })
      .filter((item) => item.isFile() && item.name.endsWith('.js'))
      .map((item) => readFileSync(join(item.parentPath, item.name), 'utf8'))
      .join('\n');

  for (const combination of OUTPUT_LAYOUTS) {
    for (const args of [[], ['--minify'], ['--target=es5']]) {
      const [layout, format] = combination;
      test(
        `${layout} ${format} ${args.join(' ')}`.trim(),
        async () => {
          const results: Record<string, string> = {};
          const expected: Record<string, string> = {};
          for (const [index, [title]] of programs.entries()) {
            const before = new Set(readdirSync(fixture.dir));
            const [shown] = await buildAndRunEntries(fixture.dir, [name(index)], combination, args);
            const out = readdirSync(fixture.dir).find((item) => !before.has(item))!;
            // Preserved files keep all their exports. In ES5 chunks a variable is written when it is set.
            const exact =
              layout !== 'preserve-modules' &&
              !(layout === 'splitting' && args.includes('--target=es5'));
            const extra =
              exact && title in known && text(join(fixture.dir, out)).includes('UNREAD');
            results[title] = shown + (extra ? ' and what nobody reads' : '');
            expected[title] = (await runNode(join(fixture.dir, name(index)))).stdout;
          }
          expect(results).toEqual(expected);
        },
        120_000,
      );
    }
  }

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
