import { describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntcInDir } from './helpers';

// `require("./x")` 를 부르는 이름이 파일의 매개변수나 변수이면 import 가 아니다. 이름만 보고 모두 파일로 바꾸어, 찾지
// 못하면 빌드가 실패하고 같은 이름의 파일이 있으면 그 파일의 값이 나왔다.
async function run(files: Record<string, string>, ...args: string[]) {
  const fixture = await createFixture(files);
  try {
    const entry = files['entry.ts'] ? 'entry.ts' : 'entry.js';
    const built = await runZntcInDir(fixture.dir, ['--bundle', entry, '-o', 'out.cjs', ...args]);
    expect(built.exitCode, built.stderr).toBe(0);
    return (await runNode(join(fixture.dir, 'out.cjs'))).stdout;
  } finally {
    await fixture.cleanup();
  }
}

describe('a require that the file declares', () => {
  for (const args of [
    ['--format=cjs', '--platform=node'],
    ['--format=iife'],
    ['--format=iife', '--minify'],
    ['--format=iife', '--target=es5'],
    ['--format=iife', '--platform=react-native', '--define:__DEV__=false'],
  ]) {
    const form = args.join(' ');
    test(`in a file made by Browserify, ${form}`, async () => {
      const files = {
        'entry.js': "require('./bundle.js');",
        'inner.js': "module.exports = 'a file next to it';",
        'bundle.js': `(function (modules, names) {
          const loaded = {};
          const load = (name) => {
            if (!loaded[name]) modules[name](load, (loaded[name] = { exports: {} }), loaded[name].exports);
            return loaded[name].exports;
          };
          for (const name of names) load(name);
        })({
          './main': function (require, module, exports) { console.log(require('./inner.js'), require('./missing.js')); },
          './inner.js': function (require, module, exports) { module.exports = 'inner'; },
          './missing.js': function (require, module, exports) { module.exports = 'missing'; },
        }, ['./main']);`,
      };
      expect(await run(files, ...args)).toBe('inner missing');
    });

    test(`next to the one of the file, ${form}`, async () => {
      const files = {
        'entry.js': `
          import first from './value.js';
          const outer = require('./value.js');
          function own() { const require = (path) => 'own ' + path; return require('./value.js') + require('./none.js'); }
          { let require = (path) => path.length; console.log(first, outer, own(), require('./value.js')); }
          export { last } from './last.js';`,
        'value.js': "module.exports = 'file';",
        'last.js': "export const last = console.log('last');",
      };
      expect(await run(files, ...args)).toBe('last\nfile file own ./value.jsown ./none.js 10');
    });
  }

  test('may be made by createRequire or only have a type', async () => {
    const files = {
      'entry.ts': `
        import { createRequire } from 'node:module';
        import * as nodeModule from 'node:module';
        import { typed } from './typed.ts';
        const require = createRequire(import.meta.url);
        let other: NodeRequire; other = nodeModule.createRequire(import.meta.url);
        console.log(require('./value.cjs'), typeof other, typed);`,
      'typed.ts':
        "declare const require: (path: string) => string; export const typed = require('./value.cjs');",
      'value.cjs': "module.exports = 'file';",
    };
    expect(await run(files, '--format=cjs', '--platform=node')).toBe('file function file');
  });
});
