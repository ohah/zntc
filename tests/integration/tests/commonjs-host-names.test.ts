import { describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntcInDir } from './helpers';

// Node 는 CommonJS 파일에 `require` · `module` · `exports` 를 준다. 번들은 그 파일을 함수로 감싸고 `require("…")` 를
// 바꾸지만 `typeof require` 는 그대로 두었다. 브라우저에는 `require` 가 없으므로 UMD 파일이 다른 길로 갔다.
const FORMS: [string, string[]][] = [
  ['esm', ['--format=esm']],
  ['esm, neutral', ['--format=esm', '--platform=neutral']],
  ['esm, Node', ['--format=esm', '--platform=node']],
  ['cjs', ['--format=cjs']],
  ['cjs, Node', ['--format=cjs', '--platform=node']],
  ['iife', ['--format=iife']],
  ['umd', ['--format=umd', '--global-name=G']],
  ['React Native', ['--format=iife', '--platform=react-native', '--define:__DEV__=false']],
];
const VARIANTS = [[], ['--minify'], ['--target=es5']];

/** Runs a script where there is no `require`, as in a browser. */
const PAGE = `const fs = require('fs'); const page = { console }; page.window = page.self = page.global = page;
  require('vm').runInNewContext(fs.readFileSync(__dirname + '/out.cjs', 'utf8'), page);`;

async function outputs(files: Record<string, string>, forms = FORMS, variants = VARIANTS) {
  const fixture = await createFixture({ 'page.cjs': PAGE, ...files });
  const found: Record<string, string> = {};
  try {
    for (const [form, args] of forms) {
      for (const variant of variants) {
        const name = [form, ...variant].join(' ');
        const script = args[0] === '--format=esm' ? 'out.mjs' : 'out.cjs';
        const options = [...args, ...variant, '-o', script];
        const built = await runZntcInDir(fixture.dir, ['--bundle', 'entry.js', ...options]);
        expect(built.exitCode, `${name}: ${built.stderr}`).toBe(0);
        const inNode = script === 'out.mjs' || args[0] === '--format=cjs';
        const { stdout, stderr } = await runNode(join(fixture.dir, inNode ? script : 'page.cjs'));
        found[name] = stdout + stderr;
      }
    }
  } finally {
    await fixture.cleanup();
  }
  return found;
}

const same = (found: Record<string, string>, expected: string) =>
  Object.fromEntries(Object.keys(found).map((name) => [name, expected]));

describe('what a CommonJS file asks about its own names', () => {
  test('a UMD file finds the file that it extends', async () => {
    const found = await outputs({
      'entry.js':
        "import moment from './moment.js'; import './locale/ko.js'; console.log(moment.locales.join());",
      'moment.js': `(function (global, factory) {
        typeof exports === 'object' && typeof module !== 'undefined' ? module.exports = factory() :
        typeof define === 'function' && define.amd ? define(factory) : global.moment = factory()
      }(this, (function () { 'use strict'; return { locales: ['en'], defineLocale(name) { this.locales.push(name); } }; })));`,
      'locale/ko.js': `(function (global, factory) {
        typeof exports === 'object' && typeof module !== 'undefined' && typeof require === 'function' ? factory(require('../moment.js')) :
        typeof define === 'function' && define.amd ? define(['../moment.js'], factory) : factory(global.moment)
      }(this, (function (moment) { 'use strict'; moment.defineLocale('ko'); })));`,
    });
    expect(found).toEqual(same(found, 'en,ko'));
  });

  test('typeof', async () => {
    const found = await outputs({
      'entry.js': "import names from './names.cjs'; console.log(names.all);",
      'names.cjs': `
        const types = [typeof require, typeof (module), typeof exports, typeof define];
        const own = (require, module, exports, define) => [typeof require, typeof module, typeof exports, typeof define];
        class Names { require = 1; static define() {} types() { return [typeof this.require, typeof Names.define, typeof this.module]; } }
        module.exports = { all: [types, own(1, '', true), new Names().types(), typeof { require }.require].join(' ') };`,
    });
    expect(found).toEqual(
      same(
        found,
        'function,object,object,undefined number,string,boolean,undefined number,function,undefined function',
      ),
    );
  });

  test('a page with an AMD loader does not get the package', async () => {
    const files = {
      'entry.js': `globalThis.define = Object.assign(() => console.log('loader'), { amd: {} }); const { name } = require('./umd.js'); console.log(name);`,
      'umd.js': `(function (root, factory) {
        if (typeof define === 'function' && define.amd) define([], factory);
        else if (typeof exports === 'object') module.exports = factory();
        else root.umd = factory();
      })(this, () => ({ name: 'umd' }));`,
    };
    const found = await outputs(files);
    expect(found).toEqual(same(found, 'umd'));
  });

  test('a file with other values under these names', async () => {
    const found = await outputs({
      'entry.js': "import './reassigned.cjs';",
      'reassigned.cjs': `
        const before = typeof exports; exports = module.exports = function api() {};
        console.log(before, typeof exports, typeof module);`,
    });
    expect(found).toEqual(same(found, 'object function object'));
  });

  test('without the other branches when minified', async () => {
    const fixture = await createFixture({
      'entry.js': "import value from './umd.js'; console.log(value);",
      'umd.js': `!function (root, factory) { "object" == typeof exports && "undefined" != typeof module ? module.exports = factory() : "function" == typeof define && define.amd ? define(factory) : root.umdName = factory() }(this, function () { return 'umd' });`,
    });
    try {
      const args = ['--bundle', 'entry.js', '--format=esm', '--minify'];
      const { stdout } = await runZntcInDir(fixture.dir, args);
      expect(stdout).toContain('umd');
      expect(stdout).not.toMatch(/define|umdName|typeof exports/);
    } finally {
      await fixture.cleanup();
    }
  });
});

describe('require as a value', () => {
  const files = {
    'entry.js': "import './reads.cjs';",
    // Browserify 가 만든 파일은 언제나 이렇게 묻는다.
    'reads.cjs': `
      const own = typeof require == 'function' && require;
      let code; try { own('./not-' + 'here.js'); } catch (error) { code = error.code; }
      let other; try { require(['./not-here.js'][0]); } catch (error) { other = error.code; }
      console.log(typeof own, code, other, require.main === module, typeof { require }.require);`,
  };
  test('throws like Node where nothing is found', async () => {
    const found = await outputs(files);
    expect(found).toEqual(same(found, 'function MODULE_NOT_FOUND MODULE_NOT_FOUND false function'));
  });

  test('is the one of Node in output for Node', async () => {
    const node = FORMS.filter(([form]) => form.endsWith('Node'));
    const found = await outputs(
      {
        'entry.js': "import './reads.cjs';",
        'reads.cjs':
          "const name = ['node:path'][0]; console.log(require(name).posix.join('a', 'b'));",
      },
      node,
    );
    expect(found).toEqual(same(found, 'a/b'));
  });

  test('has no helper in files that only import', async () => {
    const fixture = await createFixture({
      'entry.js': "console.log(require('./a.js'), typeof require);",
      'a.js': 'module.exports = 1;',
    });
    try {
      for (const platform of ['browser', 'node']) {
        const args = ['--bundle', 'entry.js', '--format=esm', `--platform=${platform}`];
        const { stdout } = await runZntcInDir(fixture.dir, args);
        expect(stdout).toContain('"function"');
        expect(stdout).not.toMatch(/__runtimeRequire|createRequire/);
      }
    } finally {
      await fixture.cleanup();
    }
  });
});

// Node 의 ES 모듈에는 이 이름들이 없다. `"module"` 필드로 찾은 파일은 번들러만 읽으므로 CommonJS 와 같다.
describe('ES modules', () => {
  test('for Node have no require, those for bundlers have one', async () => {
    const found = await outputs(
      {
        'package.json': '{"type":"module"}',
        'entry.js':
          "import { type } from './own.mjs'; import { type as other } from 'package'; console.log(type, other);",
        'own.mjs': 'export const type = typeof require;',
        'node_modules/package/package.json': '{"name":"package","module":"module.js"}',
        'node_modules/package/module.js': 'export const type = typeof require;',
      },
      FORMS.filter(([form]) => ['esm', 'iife', 'umd'].includes(form)),
    );
    expect(found).toEqual(same(found, 'undefined function'));
  });

  test('have one in React Native', async () => {
    const found = await outputs(
      {
        'entry.js': "import { type } from './own.mjs'; console.log(type);",
        'own.mjs': 'export const type = typeof require;',
      },
      FORMS.filter(([form]) => form === 'React Native'),
    );
    expect(found).toEqual(same(found, 'function'));
  });
});
