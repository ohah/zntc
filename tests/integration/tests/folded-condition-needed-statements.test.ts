import { afterEach, describe, expect, test } from 'bun:test';
import { readdirSync } from 'node:fs';
import { join } from 'node:path';
import { buildAndRunEntries, createFixture, OUTPUT_LAYOUTS, undeclaredNames } from './helpers';

// Folding a condition whose remaining branch is a call adds nodes to the tree. The writer took
// the last node for the program, found no statement to leave out, and wrote all of them, but
// the imports that only the unneeded ones use were already dropped. Redux Toolkit stopped so:
// "weakMapMemoize is not defined".
const CONDITIONS = {
  env: "process.env.NODE_ENV === 'production' ? message() : 2",
  flag: 'FLAG ? message() : 2',
  meta: 'import.meta.env.PROD ? message() : 2',
  nested: "FLAG ? (process.env.NODE_ENV === 'production' ? message() : 1) : 2",
  and: 'FLAG && message()',
  none: 'message()',
};
const DEFINES = [
  '--define:process.env.NODE_ENV="production"',
  '--define:FLAG=true',
  '--define:import.meta.env.PROD=true',
];
const STATEMENTS = {
  variable: 'const local = (f) => make(f); const unneeded = /* @__PURE__ */ local(dep);',
  joined: 'const local = (f) => make(f), unneeded = /* @__PURE__ */ local(dep);',
  joinedWithNeeded:
    'const five = () => 5, local = (f) => make(f), unneeded = /* @__PURE__ */ local(dep);',
  function: 'function unneeded() { return make(dep); }',
  class: 'class unneeded { run() { return make(dep); } }',
  notPure:
    'const local = (f) => make(f); const kept = local(dep); globalThis.kept = (globalThis.kept ?? 0) + kept.f(1);',
};

const unneeded = (id: string) =>
  `import { outer_${id} } from './outer_${id}.js';
const run_${id} = (f) => f; const unneeded_${id} = /* @__PURE__ */ run_${id}(outer_${id});
export const other_${id} = () => FLAG ? run_${id}() : 2;
`;

function files(): Record<string, string> {
  const result: Record<string, string> = {
    'package.json': '{"type":"module","sideEffects":false}',
    // Files that are the entry of a chunk, of the output, a namespace and a wrapper.
    'later.js': `${unneeded('later')}
import { read } from './lib_function_env.js'; export const later = read();`,
    'space.js': `${unneeded('space')} export const space = 'space';`,
    'passes-on.js': "export * as space from './space.js';",
    'required.js': `${unneeded('required')} export const required = 'required';`,
  };
  for (const id of ['index', 'later', 'space', 'required']) {
    result[`outer_${id}.js`] = `export const outer_${id} = (x) => x;`;
  }
  const names: string[] = [];
  for (const [kind, statement] of Object.entries(STATEMENTS)) {
    for (const [name, condition] of Object.entries(CONDITIONS)) {
      const id = `${kind}_${name}`;
      // Every file has its own names, so that a missing one is not found in another file.
      const own = (code: string) => code.replace(/\b(dep|make)\b/g, `$1_${id}`);
      result[`dep_${id}.js`] = own(
        'export const dep = (x) => x; export const make = (f) => ({ f });',
      );
      result[`lib_${id}.js`] = `import { ${own('dep, make')} } from './dep_${id}.js';
${own(statement)}
export function other() { return ${condition}; }
function message() { return 'message'; }
export function read() { return ${kind === 'joinedWithNeeded' ? 'five()' : 5}; }`;
      names.push(id);
    }
  }
  result['index.js'] =
    unneeded('index') +
    `${names.map((name) => `import { read as ${name} } from './lib_${name}.js';`).join('\n')}
console.log([${names.join()}].reduce((sum, read) => sum + read(), 0), globalThis.kept);
import('./later.js').then((m) => console.log(m.later));
import { space } from './passes-on.js';
const pick = (object, name) => object[name];
console.log(pick(space, 'space'), require('./required.js').required);`;
  return result;
}

describe('statements that nobody needs, next to a folded condition', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  for (const layout of OUTPUT_LAYOUTS) {
    for (const args of [[], ['--minify']]) {
      test([...layout, ...args].join(' '), async () => {
        const created = await createFixture(files());
        cleanup = created.cleanup;
        const all = [...DEFINES, ...args];
        const [index] = await buildAndRunEntries(created.dir, ['index.js'], layout, all);
        expect(index.trim()).toBe('180 6\nspace required\n5');
        // Most of the names stand where this run does not come by.
        const out = readdirSync(created.dir).find((name) => name.startsWith('out-'))!;
        expect(await undeclaredNames(join(created.dir, out))).toEqual([]);
      });
    }
  }

  // The constant is read in the branch that goes, too. That read was subtracted twice, so the
  // declaration went while another read still had the name.
  for (const layout of OUTPUT_LAYOUTS) {
    test(`a constant in both branches: ${layout.join(' ')}`, async () => {
      const kinds = Object.entries(CONDITIONS).filter(
        ([name]) => name !== 'and' && name !== 'none',
      );
      const own = Object.fromEntries(
        kinds.map(([name, condition]) => [
          `constant_${name}.js`,
          `const tag_${name} = 'tag';
const onError = (...args) => \`\${tag_${name}}/error\`;
export const create = (options = {}) => {
  const { handler = onError } = options;
  const check = (value) => { if (value) throw new Error(${condition.replace('2', `\`\${tag_${name}}: 2\``)}); };
  return () => { check(false); return handler(); };
};
function message() { return 'message'; }`,
        ]),
      );
      const created = await createFixture({
        'package.json': '{"type":"module"}',
        ...own,
        'index.js': `${kinds.map(([name]) => `import { create as ${name} } from './constant_${name}.js';`).join('\n')}
console.log([${kinds.map(([name]) => `${name}()()`).join()}].join());`,
      });
      cleanup = created.cleanup;
      const args = [...DEFINES, '--minify'];
      const [index] = await buildAndRunEntries(created.dir, ['index.js'], layout, args);
      const out = readdirSync(created.dir).find((name) => name.startsWith('out-'))!;
      expect(await undeclaredNames(join(created.dir, out))).toEqual([]);
      expect(index.trim()).toBe(kinds.map(() => 'tag/error').join());
    });
  }
});
