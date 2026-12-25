import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { OUTPUT_LAYOUTS, buildAndRunEntries, createFixture, runNode } from './helpers';

// `require()` 로도 읽는 ES 모듈은 함수로 감싸므로, 그 청크는 불러오기만 해서는 실행되지 않는다.
// `import()` 하는 쪽이 실행하지 않아서 `m.default is not a function` 으로 끝났다.
const files = {
  'package.json': '{"type":"module"}',
  'log.js': 'export const log = []; export const add = (text) => log.push(text);',
  'counter.js':
    "import { add } from './log.js'; add('counter runs'); export let n = 1; export const up = () => ++n; export default () => 'called';",
  'barrel.js':
    "export * from './counter.js'; export { default as call } from './counter.js'; export * as inner from './counter.js'; export const own = 5;",
  // 이름이 래퍼 함수의 이름과 같다.
  'names.js': 'export const init_names = 5; export const exports_names = 6;',
  'broken.js': "export const x = 1; throw new Error('broken on purpose');",
  'read.cjs':
    "exports.counter = () => require('./counter.js'); exports.barrel = () => require('./barrel.js'); exports.names = () => require('./names.js'); exports.broken = () => require('./broken.js');",
};
const head =
  "import read from './read.cjs'; import { log } from './log.js'; console.log(log.length);";
const programs: Record<string, string> = {
  'import() first': `${head} import('./counter.js').then((m) => { console.log(m.default(), m.up(), read.counter().n, m.n, log.join()); });`,
  'require() first': `${head} console.log(read.counter().up()); import('./counter.js').then((m) => { console.log(m.n, m.up(), read.counter().n, log.join()); });`,
  'import() twice': `${head} Promise.all([import('./counter.js'), import('./counter.js')]).then(([a, b]) => { console.log(a === b, a.up(), b.n, log.join(), Object.keys(a).filter((k) => k !== 'default' && k !== 'module.exports').join()); if (log.length > 3) read.counter(); });`,
  'export *': `${head} import('./barrel.js').then((m) => { console.log(m.call(), m.up(), m.inner.n, m.own, read.barrel().n, log.join()); });`,
  'names of the wrapper': `${head} import('./names.js').then((m) => { console.log(m.init_names, m.exports_names, read.names().init_names); });`,
  'an error in the file': `${head} import('./broken.js').then(() => console.log('no error'), (e) => { console.log(e.message); if (log.length > 3) read.broken(); });`,
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('import() of a file that require() reads, too', () => {
  for (const [n, [name, code]] of Object.entries(programs).entries()) {
    test(`${name}: runs the file once`, async () => {
      const fixture = await createFixture({ ...files, 'main.js': code });
      cleanup = fixture.cleanup;
      const expected = (await runNode(join(fixture.dir, 'main.js'))).stdout;
      for (const [i, layout] of OUTPUT_LAYOUTS.entries()) {
        // 프로그램들이 옵션을 나눠 맡는다.
        const args = [[], ['--minify'], ['--target=es5']][(n + i) % 3];
        expect(
          await buildAndRunEntries(fixture.dir, ['main.js'], layout, args),
          [...layout, ...args].join(' '),
        ).toEqual([expected]);
      }
    }, 60_000);
  }

  // React Native 의 번들은 모든 파일을 감싼다.
  test('runs on React Native with a loader of the app', async () => {
    const fixture = await createFixture({
      ...files,
      'slow.js':
        "const wait = await new Promise((done) => setTimeout(() => done('waited'), 10)); export const value = wait;",
      'main.js':
        "import { log } from './log.js'; import('./counter.js').then((m) => { console.log(m.default(), m.up(), log.join()); return import('./slow.js'); }).then((m) => console.log(m.value));",
    });
    cleanup = fixture.cleanup;
    const expected = (await runNode(join(fixture.dir, 'main.js'))).stdout;
    for (const args of [[], ['--minify']]) {
      expect(
        await buildAndRunEntries(
          fixture.dir,
          ['main.js'],
          ['splitting', 'iife'],
          ['--platform=react-native', ...args],
        ),
        args.join(' '),
      ).toEqual([expected]);
    }
  });
});
