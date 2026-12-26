import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import ts from 'typescript';
import { buildSync, close, init, transpile } from '../../../packages/core/index';
import { createFixture, runNode, runZntc } from './helpers';

// One file as CommonJS, without a bundle. The expected text is what the outputs of esbuild, Babel and
// TypeScript show as well; for TypeScript the test asks again.
const observer = `
globalThis.log = [];
const show = (value, depth = 0) =>
  typeof value === 'function' ? 'fn'
  : value === null || typeof value !== 'object' || depth > 2 ? value
  : Array.isArray(value) ? value.map((one) => show(one, depth + 1))
  : Object.fromEntries(Object.keys(value).sort().map((key) => [key, show(value[key], depth + 1)]));
const module_ = require(process.argv[2]);
const before = show(module_);
const run = typeof module_.run === 'function' ? module_.run() : undefined;
Promise.resolve(run).then((result) => {
  const seen = [before, module_.__esModule === true ? 'es' : 'cjs'];
  if (log.length) seen.push(log);
  if (run !== undefined) seen.push(show(result), show(module_));
  console.log(JSON.stringify(seen));
});
`;

interface Case {
  code: string;
  shown: string;
  /** TypeScript shows something else here, and is wrong about it. */
  typescript?: false;
  file?: string;
}

const cases: Record<string, Case> = {
  'a default next to names': {
    code: "export default function main() { return 'main'; }\nexport const a = 1, b = 2;\nexport class C {}",
    shown: '[{"C":"fn","a":1,"b":2,"default":"fn"},"es"]',
  },
  'values that change': {
    code: 'export let count = 0; export function run() { count++; } export { count as total };',
    shown: '[{"count":0,"run":"fn","total":0},"es"]',
  },
  'values that change, seen from outside': {
    code: 'export let count = 0; export { count as total }; export const run = () => { ({ count } = { count: 5 }); count++; [count] = [count + 1]; return count; };',
    shown: '[{"count":0,"run":"fn","total":0},"es",7,{"count":7,"run":"fn","total":7}]',
  },
  'a default that changes': {
    code: 'let v = 1; export { v as default }; export function run() { v = 2; return v; }',
    shown: '[{"default":1,"run":"fn"},"es",2,{"default":2,"run":"fn"}]',
  },
  'an import below its use': {
    code: "log.push('body ' + typeof name);\nimport { name } from 'marked';\nexport const seen = name;",
    shown: '[{"seen":"n"},"es",["body string"]]',
    typescript: false,
  },
  'an export above its declaration': {
    code: "export { x, f as g }; var x = 3; function f() { return 'f'; }",
    shown: '[{"g":"fn","x":3},"es"]',
  },
  'defaults of both kinds of packages': {
    code: "import m, { name } from 'marked'; import p, { more } from 'plain'; import * as ns from 'marked'; import * as pn from 'plain'; import { default as again } from 'plain';\nexport const r = [m, name, p(), more, ns.default, ns.name, pn.more, typeof pn.default, again()];",
    shown: '[{"r":["d","n","p","m","d","n","m","function","p"]},"es"]',
  },
  'a default in a file that Node reads as a module': {
    code: "import m from 'marked'; import p from 'plain'; export const r = [m.default, p()];",
    shown: '[{"r":["d","p"]},"es"]',
    typescript: false,
    file: 'node.mjs',
  },
  'a whole module and few names': {
    code: "import * as all from 'plain'; const shape = { answer: all.more }; export const r = shape.answer;",
    shown: '[{"r":"m"},"es"]',
  },
  'a module of Node': {
    code: "import path, { sep } from 'node:path'; import * as url from 'url'; export const r = [path.sep === sep, typeof url.parse];",
    shown: '[{"r":[true,"function"]},"es"]',
  },
  'whole modules': {
    code: "export * as ns from 'marked'; export * as 'a string' from 'plain';",
    shown:
      '[{"a string":{"default":"fn","more":"m"},"ns":{"__esModule":true,"bump":"fn","default":"d","live":0,"name":"n"}},"es"]',
    typescript: false,
  },
  'export * and an own name': {
    code: "export * from 'marked'; export const name = 'own';",
    shown: '[{"bump":"fn","live":0,"name":"own"},"es"]',
  },
  'names of other packages': {
    code: "export { default, live } from 'marked'; export { default as p, more as 'x-y' } from 'plain';",
    shown: '[{"default":"d","live":0,"p":"fn","x-y":"m"},"es"]',
  },
  'names that are no variables': {
    code: "const v = 1; export { v as 'a-b', v as 'default' }; import { 'more' as m } from 'plain'; export { m };",
    shown: '[{"a-b":1,"default":1,"m":"m"},"es"]',
  },
  'an imported value that changes': {
    code: "import { live, bump } from 'marked'; export function run() { const before = live; bump(); return live - before; }",
    shown: '[{"run":"fn"},"es",1,{"run":"fn"}]',
  },
  'a call of an import has no this': {
    code: "import { self } from 'self'; import * as all from 'self'; export const r = [self(), all.self() === undefined, self``];",
    shown: '[{"r":["none",false,"none"]},"es"]',
  },
  'this at the top': {
    code: 'export const t = [this === undefined, (() => this === undefined)()]; export const f = function () { return this; };',
    shown: '[{"f":"fn","t":[true,true]},"es"]',
    typescript: false,
  },
  'imports for their effects': {
    code: "import 'marked'; import {} from 'plain'; log.push('ran'); export {};",
    shown: '[{},"es",["ran"]]',
  },
  'import()': {
    code: "export const run = () => import('plain').then((ns) => [typeof ns.default, ns.more]);",
    shown: '[{"run":"fn"},"es",["function","m"],{"run":"fn"}]',
  },
  'names of CommonJS that the file uses itself': {
    code: "import value, { name } from 'marked'; const exports = 1, module = 2, require = 3, import_Marked = 4, __toESM = 5, __defProp = 6, _default = 7; export default name; export const all = [exports, module, require, import_Marked, __toESM, __defProp, _default, value];",
    shown: '[{"all":[1,2,3,4,5,6,7,"d"],"default":"n"},"es"]',
    typescript: false,
  },
  'names that a function hides': {
    code: "import { name } from 'marked'; export const run = (import_Marked) => { const exports = {}; return [name, import_Marked, exports]; };",
    shown: '[{"run":"fn"},"es",["n",null,{}],{"run":"fn"}]',
  },
  'a file without import and export': {
    code: 'module.exports = { old: 1, self: this === exports };',
    shown: '[{"old":1,"self":true},"cjs"]',
  },
  TypeScript: {
    file: 'types.ts',
    code: "import { type Only, name } from 'marked'; import type { Gone } from 'gone'; import Unused from 'gone'; export enum E { A, B = 5 } export namespace N { export const x: number = 1; } export namespace N { export const y = 2; } export abstract class K { constructor(public p: Only) {} } export declare const nothing: Gone; export type T = Unused; export interface I {} export default E.B; export const n = name;",
    shown:
      '[{"E":{"0":"A","5":"B","A":0,"B":5},"K":"fn","N":{"x":1,"y":2},"default":5,"n":"n"},"es"]',
  },
  'TypeScript with export =': {
    file: 'assigned.ts',
    code: "import path = require('path'); namespace N { export const b = 1; } import a = N.b; export = { a, sep: typeof path.sep };",
    shown: '[{"a":1,"sep":"string"},"cjs"]',
    typescript: false,
  },
  JSX: {
    file: 'view.tsx',
    code: 'export const view = <a href="x">{1}</a>; export default () => <></>;',
    shown: '[{"default":"fn","view":{"props":{"children":1,"href":"x"},"type":"a"}},"es"]',
  },
};

describe('one file as CommonJS', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  beforeAll(async () => {
    init(process.env.ZNTC_NAPI_PATH);
    const main = '{ "main": "index.js" }';
    fixture = await createFixture({
      'package.json': '{}',
      'tsconfig.json': '{ "compilerOptions": { "jsx": "react-jsx" } }',
      'node_modules/marked/package.json': main,
      'node_modules/marked/index.js':
        "exports.__esModule = true; exports.default = 'd'; exports.name = 'n'; exports.live = 0; exports.bump = () => { exports.live++; };",
      'node_modules/plain/package.json': main,
      'node_modules/plain/index.js':
        "module.exports = function plain() { return 'p'; }; module.exports.more = 'm';",
      'node_modules/self/package.json': main,
      'node_modules/self/index.js':
        "'use strict'; exports.__esModule = true; exports.self = function () { return this === undefined ? 'none' : 'some'; };",
      'node_modules/react/package.json': main,
      'node_modules/react/jsx-runtime.js':
        "exports.Fragment = 'fragment'; exports.jsx = exports.jsxs = (type, props) => ({ type, props });",
    });
  });
  afterAll(async () => {
    close();
    await fixture.cleanup();
  });

  const observe = async (folder: string, name: string, code: string) => {
    mkdirSync(join(fixture.dir, folder), { recursive: true });
    const file = join(fixture.dir, folder, `${name}.cjs`);
    writeFileSync(file, code);
    const watcher = join(fixture.dir, folder, `${name}.observe.cjs`);
    writeFileSync(watcher, observer.replace('process.argv[2]', JSON.stringify(file)));
    return (await runNode(watcher)).stdout;
  };

  test.each(Object.keys(cases))('%s', async (title) => {
    const { code, shown, typescript, file = 'plain.js' } = cases[title];
    const name = title.replaceAll(/\W+/g, '-');
    const source = join(fixture.dir, name + file.slice(file.lastIndexOf('.')));
    writeFileSync(source, code);
    for (const form of [[], ['--minify'], ['--target=es5'], ['--target=es5', '--minify']]) {
      const out = join(fixture.dir, 'out.cjs');
      const built = await runZntc([source, '--format=cjs', ...form, '-o', out]);
      expect(built.exitCode, built.stderr).toBe(0);
      const output = readFileSync(out, 'utf8');
      expect(await observe(`cli${form.join('')}`, name, output), `${form.join()}\n${output}`).toBe(
        shown,
      );
    }
    const api = transpile(code, { filename: source, format: 'cjs', jsx: 'automatic' }).code;
    expect(await observe('api', name, api), api).toBe(shown);
    if (typescript === false) return;
    const reference = ts.transpileModule(code, {
      fileName: source,
      compilerOptions: {
        module: ts.ModuleKind.CommonJS,
        target: ts.ScriptTarget.ES2022,
        esModuleInterop: true,
        allowJs: true,
        jsx: ts.JsxEmit.ReactJSX,
      },
    }).outputText;
    expect(await observe('typescript', name, reference), reference).toBe(shown);
  });

  test('the option for the form of the exports does what it does for a bundle', async () => {
    const files = {
      'only-default': 'export default 5;',
      'default-function': 'export default function main() {}',
      names: 'export const a = 1;',
      both: 'export const a = 1; export default 5;',
    };
    for (const [name, text] of Object.entries(files)) {
      const source = join(fixture.dir, `${name}.js`);
      writeFileSync(source, text);
      for (const outputExports of ['auto', 'named', 'default', 'none'] as const) {
        const options = { format: 'cjs', outputExports } as const;
        const seen = await Promise.all(
          [
            () => transpile(text, { filename: source, ...options }).code,
            () => {
              const bundle = buildSync({ entryPoints: [source], write: false, ...options });
              if (bundle.errors.length > 0) throw new Error('refused');
              return bundle.outputFiles[0].text;
            },
          ].map(async (make, index) => {
            let code: string;
            try {
              code = make();
            } catch {
              return 'refused';
            }
            return await observe(`form${index}`, `${name}-${outputExports}`, code);
          }),
        );
        expect(seen[0], `${name} ${outputExports}`).toBe(seen[1]);
      }
    }
    expect(() => transpile(files.both, { format: 'cjs', outputExports: 'default' })).toThrow(
      'outputExports "default" needs a file with a default export and nothing else',
    );
    const out = join(fixture.dir, 'form.cjs');
    const built = await runZntc([
      join(fixture.dir, 'only-default.js'),
      '--format=cjs',
      '--output-exports=auto',
      '-o',
      out,
    ]);
    expect(built.exitCode, built.stderr).toBe(0);
    expect((await runNode(out)).stderr).toBe('');
    expect(readFileSync(out, 'utf8')).toContain('module.exports = ');
  });

  test('"esModuleInterop": false reads the default as TypeScript does', async () => {
    const code =
      "import m, { name } from 'marked'; import p from 'plain'; import * as ns from 'plain'; import path from 'path'; export const r = [m, name, typeof p, typeof ns, typeof path];";
    const compilerOptions = { esModuleInterop: false };
    const plain = transpile(code, {
      filename: 'a.ts',
      format: 'cjs',
      tsconfigRaw: JSON.stringify({ compilerOptions }),
    }).code;
    const reference = ts.transpileModule(code, {
      compilerOptions: { ...compilerOptions, module: ts.ModuleKind.CommonJS },
    }).outputText;
    const shown = '[{"r":["d","n","undefined","function","undefined"]},"es"]';
    expect(await observe('raw', 'interop', plain), plain).toBe(shown);
    expect(await observe('raw', 'reference', reference), reference).toBe(shown);
  });

  test('the start of the file and the source map', async () => {
    const code = [
      '#!/usr/bin/env node',
      '/*! license */',
      "'use strict';",
      '// about the import',
      "import { name } from 'marked';",
      '/** about f */',
      'export function f() {',
      '  return name; // the end',
      '}',
    ].join('\n');
    const { code: output, map } = transpile(code, {
      filename: 'a.js',
      format: 'cjs',
      sourcemap: true,
    });
    const lines = output.split('\n');
    expect(lines[0]).toBe('#!/usr/bin/env node');
    expect(output.match(/["']use strict["']/g)).toHaveLength(1);
    expect(output).toContain('/*! license */');
    expect(output).toContain('/** about f */');
    expect(output).toContain('// the end');
    const { SourceMap } = await import('node:module');
    const at = lines.findIndex((line) => line.includes('return import_Marked.name'));
    expect(at).toBeGreaterThan(0);
    const entry = new SourceMap(JSON.parse(map!)).findEntry(at, lines[at].indexOf('import_Marked'));
    expect([entry.originalSource, entry.originalLine, entry.originalColumn]).toEqual([
      'a.js',
      7,
      9,
    ]);
  });
});
