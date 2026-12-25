import { afterEach, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// 릴리스 번들에서는 ES 모듈이 함수 안에 있고 `init_a()` 를 불러야 값이 생긴다. JSON 은 그런 함수가 없다.
// 이 둘이 섞이면 이름공간이 빈 객체이거나, 값이 undefined 이거나, 빌드가 MissingWrapperSymbol 로 끝났다.
const files = {
  'package.json': '{"type":"module"}',
  'data.json': '{"x":1,"y":2}',
  'a.js': 'export const l = 4; export const f = () => l + 1;',
  'code.cjs': 'exports.c = 3;',
  'asJson.js': "export * as data from './data.json';",
  'importJson.js': "import * as data from './data.json'; export { data };",
  'as.js': "export * as ns from './a.js';",
  'far.js': "export { ns } from './as.js';",
  'loads.js':
    "import { c } from './code.cjs'; import * as data from './data.json'; console.log(c, JSON.stringify(data));",
};
const mains: Record<string, [string, string]> = {
  'export * as of JSON': [
    "import { data } from './asJson.js'; console.log(JSON.stringify(data), data.x);",
    '{"x":1,"y":2,"default":{"x":1,"y":2}} 1',
  ],
  'an exported namespace import of JSON': [
    "import { data } from './importJson.js'; console.log(JSON.stringify(data), data.x);",
    '{"x":1,"y":2,"default":{"x":1,"y":2}} 1',
  ],
  'JSON in a file whose own namespace is a value': [
    "import * as all from './loads.js'; console.log(Object.keys(all).length);",
    '3 {"x":1,"y":2,"default":{"x":1,"y":2}}\n0',
  ],
  'one member of export * as': ["import { ns } from './as.js'; console.log(ns.l, ns.f());", '4 5'],
  'members and the object': [
    "import { ns } from './as.js'; console.log(ns.l, Object.keys(ns).join());",
    '4 f,l',
  ],
  'one member behind two files': [
    "import { ns } from './far.js'; console.log(ns.f(), ns.l);",
    '5 4',
  ],
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

for (const [name, [code, expected]] of Object.entries(mains)) {
  test(`React Native release: ${name}`, async () => {
    const fixture = await createFixture({ ...files, 'main.js': code });
    cleanup = fixture.cleanup;
    const sortedKeys = (text: string) =>
      text.replace(/\{.*\}/g, (json) => JSON.stringify(Object.entries(JSON.parse(json)).sort()));
    for (const args of [[], ['--minify']]) {
      const out = join(fixture.dir, 'out.cjs');
      const built = await runZntc([
        '--bundle',
        join(fixture.dir, 'main.js'),
        '--platform=react-native',
        '--format=iife',
        '-o',
        out,
        ...args,
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      expect(sortedKeys((await runNode(out)).stdout), args.join()).toBe(sortedKeys(expected));
    }
  });
}
