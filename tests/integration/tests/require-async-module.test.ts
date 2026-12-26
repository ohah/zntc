import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { OUTPUT_LAYOUTS, buildAndRunEntries, createFixture } from './helpers';

// `require()` 는 top-level await 를 기다릴 수 없다. 예전에는 빌드가 성공하고 값이 `undefined` 이거나,
// 나눈 출력에서는 아무것도 실행하지 않고 0 으로 끝났다.
const slow = 'export const v = await Promise.resolve(5);';
const rejected: Record<string, { files: Record<string, string>; at: string; names: string }> = {
  'an ES module requires it': {
    files: { 'main.js': "const m = require('./slow.js');\nconsole.log(m.v);", 'slow.js': slow },
    at: 'main.js:1:',
    names: 'require("./slow.js")',
  },
  'a CommonJS module requires it': {
    files: {
      'main.js': "import c from './c.cjs'; console.log(c.v);",
      'c.cjs': "\nmodule.exports = require('./slow.js');",
      'slow.js': slow,
    },
    at: 'c.cjs:2:',
    names: 'require("./slow.js")',
  },
  'it waits for a module that it imports': {
    files: {
      'main.js': "const m = require('./middle.js'); console.log(m.w);",
      'middle.js': "import { v } from './slow.js'; export const w = v + 1;",
      'slow.js': slow,
    },
    at: 'main.js:1:',
    names: 'slow.js',
  },
  'the call is inside a function': {
    files: {
      'main.js': "globalThis.load = () => require('./slow.js'); console.log('ok');",
      'slow.js': slow,
    },
    at: 'main.js:1:',
    names: 'require("./slow.js")',
  },
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('require() of a module with top-level await', () => {
  for (const [layout, format] of OUTPUT_LAYOUTS) {
    for (const [name, { files, at, names }] of Object.entries(rejected)) {
      test(`${name}: ${layout} ${format}`, async () => {
        const fixture = await createFixture(files);
        cleanup = fixture.cleanup;
        const failure = await buildAndRunEntries(fixture.dir, ['main.js'], [layout, format]).then(
          (output) => `ran and printed ${JSON.stringify(output)}`,
          (error: Error) => error.message,
        );
        expect(failure).toContain('ZNTC0107');
        expect(failure).toContain(join(fixture.dir, at));
        expect(failure).toContain(names);
        // 원인이 있는 호출 하나만 알린다. 그 모듈을 쓰는 다른 파일은 잘못이 없다.
        expect(failure.split('ZNTC0107').length).toBe(2);
      });
    }

    test(`works when the file imports the module too: ${layout} ${format}`, async () => {
      const fixture = await createFixture({
        'main.js':
          "import { v } from './slow.js'; const m = require('./slow.js'); console.log(m.v, v);",
        'slow.js': slow,
      });
      cleanup = fixture.cleanup;
      expect(await buildAndRunEntries(fixture.dir, ['main.js'], [layout, format])).toEqual(['5 5']);
    });
  }
});
