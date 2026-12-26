import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { OUTPUT_LAYOUTS, buildAndRunEntries, createFixture, runNode } from './helpers';

// `d.cjs` 가 `require` 하므로 `a.js` 는 함수로 감싸지고, `import()` 하므로 자기 파일이 된다. 그 이름을 넘기는
// 파일이 다른 출력 파일에 있으면 거기에는 변수가 없거나(ReferenceError) 처음 값의 사본만 있었다.
const files = {
  'package.json': '{"type":"module"}',
  'a.js':
    "export const x = () => 'x'; export let n = 1; export const up = () => { n++; }; export default 'a';",
  'b.js':
    "export * from './a.js'; export const own = 'b'; export { x as renamed, n as count, default as fromA } from './a.js';",
  'c.js': "export * from './b.js';",
  'd.cjs': "exports.viaD = () => { const a = require('./a.js'); return [a.x(), a.n, a.default]; };",
};
const show =
  "const s = (o) => Object.keys(o).sort().map((k) => k + ':' + (typeof o[k] === 'function' ? 'f' : o[k])).join();";
const mains = {
  'namespace as a value': `${show} import * as b from './b.js'; import d from './d.cjs'; const o = Object(b); console.log(s(o), o.x(), String(d.viaD())); b.up(); console.log(s(o), b.n, b.count); import('./a.js').then((a) => console.log(s(a)));`,
  'names and import()': `${show} import { n, up, count } from './b.js'; import d from './d.cjs'; up(); console.log(n, count, String(d.viaD())); import('./b.js').then((b) => { b.up(); console.log(s(b), n, count); return import('./a.js'); }).then((a) => console.log(a.n));`,
  'two files in between': `${show} import d from './d.cjs'; import('./c.js').then((c) => { console.log(s(c)); c.up(); console.log(s(c), String(d.viaD())); });`,
  'only import()': `${show} import d from './d.cjs'; import('./b.js').then((b) => { const before = b.n; b.up(); console.log(before, s(b), String(d.viaD())); return import('./a.js'); }).then((a) => console.log(a.n, a.x()));`,
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('names of a wrapped file that another output file passes on', () => {
  test.each(Object.entries(mains))('%s', async (_name, code) => {
    const fixture = await createFixture({ ...files, 'main.js': code });
    cleanup = fixture.cleanup;
    const expected = (await runNode(join(fixture.dir, 'main.js'))).stdout;
    for (const [layout, format] of OUTPUT_LAYOUTS) {
      for (const args of [[], ['--minify'], ['--target=es5']]) {
        const got = await buildAndRunEntries(fixture.dir, ['main.js'], [layout, format], args);
        expect(got, [layout, format, ...args].join(' ')).toEqual([expected]);
      }
    }
  });
});
