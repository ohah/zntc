import { describe, expect, test } from 'bun:test';
import { spawnSync } from 'bun';
import { readdirSync, writeFileSync } from 'node:fs';
import { basename, join } from 'node:path';
import { createFixture, runZntc } from './helpers';

// "sideEffects": false says that nobody misses a file when nothing of it is used. Then it is not run,
// and neither is what only it imports. "pure" and "effect" are packages of their own.
const useA = "import { a } from 'barrel';\nconsole.log(a());";
const star = "export * from 'pure';\nexport * from 'effect';";
const call = "console.log('effect');";
const own = "import { b } from 'effect';\nexport const own = b();";
const useAll = "import { all } from 'barrel';\nconsole.log(Object.keys(all).join());";
const object = "console.log('effect');\nexport default { c: 'c' };";
const taken = "import object from './object.js';\nexport const { c } = object;";
type Case = {
  index: string;
  entry?: string;
  more?: Record<string, string>;
  sideEffects?: unknown;
  runs: boolean;
};
const cases: Record<string, Case> = {
  'a name from another file is used': { index: star, runs: false },
  'a bare import': { index: "import 'effect';\nexport { a } from 'pure';", runs: false },
  'the default is passed on': {
    index: "export { a as default } from 'pure';\nexport * from 'effect';",
    entry: "import a from 'barrel';\nconsole.log(a());",
    runs: false,
  },
  'a member of the namespace is used': {
    index: star,
    entry: "import * as all from 'barrel';\nconsole.log(all.a());",
    runs: false,
  },
  'nothing is used': { index: `import 'effect';\n${star}`, entry: "import 'barrel';", runs: false },
  'a barrel in a barrel': {
    index: "export * from 'inner';",
    more: {
      'node_modules/inner/package.json': '{"type":"module","main":"inner.js","sideEffects":false}',
      'node_modules/inner/inner.js': star,
    },
    runs: false,
  },
  'the effect needs the barrel': {
    index: star,
    more: {
      'node_modules/effect/effect.js':
        "import { a } from 'barrel';\nconsole.log('effect ' + a());\nexport const b = () => 'b';",
    },
    runs: false,
  },
  'only other files have effects': {
    index: "import './setup.js';\nexport { a } from 'pure';",
    more: { 'node_modules/barrel/setup.js': "console.log('effect');" },
    sideEffects: ['*.css'],
    runs: false,
  },
  // A statement of the file that nobody asks for is no reason to run it either.
  'a statement of its own is not used': {
    index: `export { a } from 'pure';\n${own}`,
    runs: false,
  },
  // Reading a property can run a getter.
  'names taken out of an import are not used': {
    index: `export { a } from 'pure';\n${taken}`,
    more: { 'node_modules/barrel/object.js': object },
    runs: false,
  },
  'a statement of its own, and export *': { index: `export * from 'pure';\n${own}`, runs: false },
  'a statement of its own, and an imported name': {
    index: `import { a } from 'pure';\nexport { a };\n${own}`,
    runs: false,
  },
  'a statement of its own, and a namespace with a name': {
    index: `export * as all from 'pure';\n${own}`,
    entry: useAll,
    runs: false,
  },
  'a statement of its own, and a member of that namespace': {
    index: `export * as all from 'pure';\n${own}`,
    entry: "import { all } from 'barrel';\nconsole.log(all.a());",
    runs: false,
  },
  'a statement of its own, and an imported namespace': {
    index: `import * as all from 'pure';\nexport { all };\n${own}`,
    entry: useAll,
    runs: false,
  },
  'a statement of its own, and the default is a namespace': {
    index: `import * as all from 'pure';\nexport default all;\n${own}`,
    entry: "import all from 'barrel';\nconsole.log(Object.keys(all).join());",
    runs: false,
  },
  'a statement of its own in a barrel behind a barrel': {
    index: "export * from 'inner';",
    more: {
      'node_modules/inner/package.json': '{"type":"module","main":"inner.js","sideEffects":false}',
      'node_modules/inner/inner.js': `export { a } from 'pure';\n${own}`,
    },
    runs: false,
  },
  'a call marked as pure': {
    index: "export { a } from 'pure';\n/* @__PURE__ */ console.log('effect');",
    runs: false,
  },
  'a call for a declaration of its own': {
    index: `export { a } from 'pure';\nimport { b } from 'effect';
export class Own {}\nOwn.title = 'Own';\nOwn.prototype.b = b;\nObject.defineProperty(Own, 'b', { value: b });`,
    runs: false,
  },
  'an enum of its own': {
    index: `export { a } from 'pure';\nimport { b } from 'effect';
export var E;\n(function (E) { E[(E.A = b)] = 'A'; })(E || (E = {}));`,
    runs: false,
  },
  'a name of another file is changed': {
    index: "import { a } from 'pure';\na.done = 'done';\nexport { a };",
    entry: "import { a } from 'barrel';\nconsole.log(a.done);",
    runs: false,
  },
  'an unused file of the package has the import': {
    index: "export * from 'pure';\nexport * from './part.js';",
    more: { 'node_modules/barrel/part.js': "import 'effect';\nexport const part = 1;" },
    runs: false,
  },
  // Vue and Angular ask in such statements whether they run in development. An import of `ref` alone
  // must not bring the rest of Vue.
  'a condition of its own': {
    index: `export * from 'pure';\nif (globalThis.process) { ${call} }`,
    runs: false,
  },
  'a condition of its own as an expression': {
    index: `export * from 'pure';\nglobalThis.process && console.log('effect');`,
    runs: false,
  },
  'a loop and a block of its own': {
    index: `export * from 'pure';\nfor (const one of [1]) { ${call} }\n{ ${call} }`,
    runs: false,
  },
  'a function of its own that is called at once': {
    index: `export * from 'pure';\n(() => { ${call} })();`,
    runs: false,
  },
  // A statement that only calls or assigns stands there for its effect, so it is run.
  'a call of its own': { index: `export { a } from 'pure';\n${call}`, runs: true },
  'an assignment of its own': {
    index: `export { a } from 'pure';\nimport { b } from 'effect';\nglobalThis.b = b;`,
    runs: true,
  },
  'a call that needs a declaration': {
    index: `export { a } from 'pure';\nconst text = 'effect';\nfunction say() { console.log(text); }\nsay();`,
    runs: true,
  },
  'a call in a barrel behind a barrel': {
    index: "export * from 'inner';",
    more: {
      'node_modules/inner/package.json': '{"type":"module","main":"inner.js","sideEffects":false}',
      'node_modules/inner/inner.js': `export { a } from 'pure';\n${call}`,
    },
    runs: true,
  },
  'a call in a file whose namespace has a name': {
    index: "import * as all from 'inner';\nexport { all };",
    entry: "import { all } from 'barrel';\nconsole.log(all.a());",
    more: {
      'node_modules/inner/package.json': '{"type":"module","main":"inner.js","sideEffects":false}',
      'node_modules/inner/inner.js': `export * from 'pure';\n${call}`,
    },
    runs: true,
  },
  // Here something of the file is needed, so it is run.
  'an export of its own is used': {
    index: "export * from 'effect';\nexport const a = () => 'a';",
    runs: true,
  },
  'an export of its own is used, and a bare import': {
    index: "import 'effect';\nexport const a = () => 'a';",
    runs: true,
  },
  'an export of its own has another file in it': {
    index:
      "import { a as pure } from 'pure';\nimport 'effect';\nconst a = () => pure();\nexport { a };",
    runs: true,
  },
  'names taken out of an import are used': {
    index: `export { a } from 'pure';\n${taken}`,
    entry: "import { a, c } from 'barrel';\nconsole.log(a() + c);",
    more: { 'node_modules/barrel/object.js': object },
    runs: true,
  },
  'the statement of its own is used': {
    index: `export { a } from 'pure';\n${own}`,
    entry: "import { a, own } from 'barrel';\nconsole.log(a() + own);",
    runs: true,
  },
  'the namespace is a value': {
    index: star,
    entry: "import * as all from 'barrel';\nconsole.log(Object.keys(all).join());",
    runs: true,
  },
  'import()': {
    index: star,
    entry: "import('barrel').then((all) => console.log(all.a()));",
    runs: true,
  },
  'require()': { index: star, entry: "console.log(require('barrel').a());", runs: true },
  'a name of the effect is used': {
    index: star,
    entry: "import { b } from 'barrel';\nconsole.log(b());",
    runs: true,
  },
  'the entry imports the effect, too': {
    index: star,
    entry: `import 'effect';\n${useA}`,
    runs: true,
  },
  'a used file of the package has the import': {
    index: "export * from 'pure';\nexport * from './part.js';",
    entry: "import { part } from 'barrel';\nconsole.log(part());",
    more: {
      'node_modules/barrel/part.js': "import 'effect';\nexport const part = () => 'part';",
    },
    runs: true,
  },
  'the package lists the file itself': { index: star, sideEffects: ['./barrel.js'], runs: true },
  'the package says nothing': { index: star, sideEffects: null, runs: true },
};

const filesOf = ({ index, entry = useA, more, sideEffects = false }: Case) => ({
  'package.json': '{"type":"module"}',
  'entry.js': entry,
  'node_modules/barrel/package.json': JSON.stringify({
    type: 'module',
    main: 'barrel.js',
    ...(sideEffects === null ? {} : { sideEffects }),
  }),
  'node_modules/barrel/barrel.js': index,
  'node_modules/pure/package.json': '{"type":"module","main":"pure.js","sideEffects":false}',
  'node_modules/pure/pure.js': "export const a = () => 'a';",
  'node_modules/effect/package.json': '{"type":"module","main":"effect.js","sideEffects":true}',
  'node_modules/effect/effect.js': "console.log('effect');\nexport const b = () => 'b';",
  ...more,
});

describe('a file without side effects of which nothing is used', () => {
  const forms = {
    esm: ['--format=esm'],
    minified: ['--format=esm', '--minify'],
    split: ['--format=esm', '--splitting'],
    'cjs for node': ['--format=cjs', '--platform=node'],
    es5: ['--format=iife', '--target=es5'],
  };
  for (const [form, flags] of Object.entries(forms)) {
    test(`does not run what it imports: ${form}`, async () => {
      const results: Record<string, string> = {};
      const expected: Record<string, string> = {};
      for (const [name, one] of Object.entries(cases)) {
        const { dir, cleanup } = await createFixture(filesOf(one));
        try {
          const out = join(dir, 'out');
          const target = flags.includes('--splitting')
            ? ['--outdir', out]
            : ['-o', join(out, 'entry.js')];
          const built = await runZntc(['--bundle', join(dir, 'entry.js'), ...target, ...flags]);
          expect(built.exitCode, name + built.stderr).toBe(0);
          const type = flags.includes('--format=esm') ? 'module' : 'commonjs';
          writeFileSync(join(out, 'package.json'), JSON.stringify({ type }));
          const { stdout, stderr } = spawnSync(['node', join(out, 'entry.js')]);
          const lines = stdout.toString().trim().split('\n').filter(Boolean);
          const effects = lines.filter((line) => line.startsWith('effect')).length;
          results[name] = `${stderr}${effects ? 'runs' : 'does not run'}, ${lines.at(-1) ?? ''}`;
          // Node runs everything. What the program itself prints has to stay the same.
          const source = spawnSync(['node', join(dir, 'entry.js')]);
          const last = one.entry?.includes('require(')
            ? 'a'
            : (source.stdout.toString().trim().split('\n').at(-1) ?? '');
          expected[name] =
            `${one.runs ? 'runs' : 'does not run'}, ${/^effect/.test(last) ? '' : last}`;
        } finally {
          await cleanup();
        }
      }
      expect(results).toEqual(expected);
    }, 120000);
  }

  test('keeps all files with --preserve-modules', async () => {
    const { dir, cleanup } = await createFixture(
      filesOf(cases['a name from another file is used']!),
    );
    try {
      const out = join(dir, 'out');
      const args = ['--bundle', join(dir, 'entry.js'), '--outdir', out, '--format=esm'];
      const built = await runZntc([...args, '--preserve-modules']);
      expect(built.exitCode, built.stderr).toBe(0);
      const files = readdirSync(out, { recursive: true, encoding: 'utf8' });
      const scripts = files.filter((name) => name.endsWith('.js')).map((name) => basename(name));
      expect(scripts.sort()).toEqual(['barrel.js', 'effect.js', 'entry.js', 'pure.js']);
    } finally {
      await cleanup();
    }
  });

  test('keeps the styles of the components that are used, and of no others', async () => {
    const component = (name: string) => ({
      [`node_modules/barrel/${name}.js`]: `import './${name}.css';\nexport const ${name} = () => '${name}';`,
      [`node_modules/barrel/${name}.css`]: `.${name} { color: red }`,
    });
    const { dir, cleanup } = await createFixture({
      ...filesOf({
        index: "import './global.css';\nexport * from './button.js';\nexport * from './dialog.js';",
        entry: "import { button } from 'barrel';\nconsole.log(button());",
        more: {
          ...component('button'),
          ...component('dialog'),
          'node_modules/barrel/global.css': '.global { color: red }',
        },
        sideEffects: ['*.css'],
        runs: false,
      }),
    });
    try {
      const out = join(dir, 'out');
      const args = ['--bundle', join(dir, 'entry.js'), '--outdir', out, '--format=esm'];
      const built = await runZntc([...args, '--splitting']);
      expect(built.exitCode, built.stderr).toBe(0);
      const css = await Bun.file(join(out, 'entry.css')).text();
      expect(css).toContain('.button');
      expect(css).not.toMatch(/dialog|global/);
    } finally {
      await cleanup();
    }
  });
});
