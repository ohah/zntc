import { afterAll, afterEach, beforeAll, describe, expect, test } from 'bun:test';
import { readFileSync, realpathSync, unlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createContext, runInContext } from 'node:vm';
import {
  close,
  init,
  watch,
  type WatchOptions,
  type WatchRebuildEvent,
} from '../../../packages/core/index';
import { createFixture } from './helpers';

// How the code of an update reaches what it imports from other modules of the app. A page loads
// the bundle as a module script, so its variables are invisible to the update. React Native runs
// it as one global script, where they are visible but may be numbered differently after an edit.

const web: Partial<WatchOptions> = { format: 'esm', platform: 'browser' };
// Older browsers need helpers for more of the code.
const old: Partial<WatchOptions> = { ...web, target: 'es5' };
const native: Partial<WatchOptions> = {
  platform: 'react-native',
  target: 'es5',
  strictExecutionOrder: true,
};

const stop: (() => Promise<void>)[] = [];
beforeAll(() => init(process.env.ZNTC_NAPI_PATH));
afterAll(() => close());
afterEach(async () => {
  for (const end of stop.splice(0)) await end();
});

/** Runs the bundle of `main.js` and applies every edit to it, as a dev server and its client do. */
async function session(files: Record<string, string>, options: Partial<WatchOptions>) {
  const fixture = await createFixture({ 'package.json': '{"type":"module"}', ...files });
  const dir = realpathSync(fixture.dir);
  const ready = Promise.withResolvers<{ errors?: unknown[] }>();
  let next = Promise.withResolvers<WatchRebuildEvent>();
  const handle = watch({
    entryPoints: [join(dir, 'main.js')],
    outfile: join(dir, 'out.js'),
    rootDir: dir,
    devMode: true,
    collectModuleCodes: true,
    ...options,
    onReady: ready.resolve,
    onRebuild: (event) => next.resolve(event),
  });
  stop.push(async () => {
    handle.stop();
    await fixture.cleanup();
  });
  expect((await ready.promise).errors ?? []).toEqual([]);

  const problems: string[] = [];
  const page = createContext({
    location: { reload: () => problems.push('reload') },
    setTimeout: (run: () => void) => run(),
    console: { ...console, error: (...text: unknown[]) => problems.push(text.join(' ')) },
  });
  const code = readFileSync(join(dir, 'out.js'), 'utf8');
  runInContext(options.platform === 'react-native' ? code : `(function () {${code}\n})()`, page);

  return {
    code,
    show: () => runInContext('show()', page) as string,
    run: (code: string) => runInContext(code, page),
    write: (name: string, text: string) => writeFileSync(join(dir, name), text),
    /** As if the page had been loaded while nothing imported the file. */
    forget: (id: string) => runInContext(`delete __zntc_modules['${id}']`, page),
    /**
     * Saves or deletes a file, applies the update and returns what went wrong. The modules in
     * `accept` take their own updates, as React components do whenever they run. Without it all of
     * them do.
     */
    async edit(
      name: string,
      text: string | null,
      { otherModules = false, accept = [] as string[] } = {},
    ) {
      return this.apply(await this.save(name, text, otherModules), accept);
    },
    async save(name: string, text: string | null, otherModules = false) {
      next = Promise.withResolvers();
      if (text === null) unlinkSync(join(dir, name));
      else writeFileSync(join(dir, name), text);
      const event = await next.promise;
      expect([event.success, event.errors ?? [], event.graphChanged ?? false]).toEqual([
        true,
        [],
        otherModules,
      ]);
      return event.updates;
    },
    apply(updates: WatchRebuildEvent['updates'], accept: string[] = []) {
      problems.length = 0;
      page.updates = updates;
      page.accept = accept;
      runInContext(
        `for (var id in __zntc_modules)
          if (!accept.length || accept.some(function (name) { return id.endsWith(name); }))
            __zntc_make_hot(id).accept()`,
        page,
      );
      runInContext('__zntc_apply_update(updates)', page);
      return [...problems];
    },
  };
}

const imports = {
  'main.js': "import './screen';",
  'named.js': `export const word = 'word';
    export function self() { return this && this !== globalThis ? 'bound' : 'unbound'; }
    export class Box { open() { return 'box'; } }`,
  'default.js': "export default function () { return 'default'; }",
  'object.js': "export default { kind: 'object' };",
  'live.js': 'export let count = 0; export const add = () => { count++; };',
  'barrel/index.js': `export { word as renamed } from '../named';
    export { default as Def } from '../default';
    export * from './star';
    export * as space from '../named';
    export * as old from '../common.cjs';`,
  'barrel/star.js': "export const star = 'star';",
  'cycle-a.js': `import { b } from './cycle-b';
    export const a = () => 'a'; export const around = () => b();`,
  'cycle-b.js': "import { a } from './cycle-a'; export const b = () => 'b' + a();",
  'common.cjs': "exports.common = 'common';",
  'mixed.js': `export const own = 'own';
    export * from './common.cjs';
    export { common as direct, default as whole } from './common.cjs';`,
  'screen.js': `import { word, self, Box } from './named';
    import def from './default';
    import object from './object';
    import * as live from './live';
    import { count, add } from './live';
    import { renamed, Def, star, space } from './barrel';
    import * as barrel from './barrel';
    import { around } from './cycle-a';
    import { common } from './common.cjs';
    import { own, common as starred, direct, whole } from './mixed';
    export { word as again } from './named';
    export { def };
    const version = 'v1';
    globalThis.show = () => {
      add();
      const keep = (value) => value;
      // Older targets need helpers for these, which are imports as well.
      class Local { #name = 'local'; get name() { return this.#name; } }
      const { ...rest } = { ...{ wait: async () => {} } };
      if (new Local().name !== 'local' || !(rest.wait() instanceof Promise)) return 'helpers';
      return [version, word, { word }.word, self(), self\`x\`, typeof self, new Box().open(), def(),
        object.kind, count, live.count, renamed, Def(), star, space.word, barrel.star,
        barrel.old.default.common, Object.keys(barrel).join('+'), keep(barrel).Def(), around(), common,
        own, starred, direct, whole.common].join(' ');
    };`,
};
const shown = (version: string, count: number, word = 'word') =>
  [version, word, word, 'unbound', 'unbound', 'function', 'box', 'default', 'object', count, count]
    .concat([word, 'default', 'star', word, 'star', 'common', 'Def+old+renamed+space+star'])
    .concat('default', 'ba')
    .concat('common', 'own', 'common', 'common', 'common')
    .join(' ');

describe.each([
  ['a page', web],
  ['a page for old browsers', old],
  ['a minified page', { ...web, minify: true }],
  ['React Native', native],
])('updates in %s', (_name, options) => {
  test('every way to import another module', async () => {
    const app = await session(imports, options);
    expect(app.show()).toBe(shown('v1', 1));
    // Every module that imports something runs once more on its own.
    for (const name of [
      'screen.js',
      'barrel/index.js',
      'cycle-a.js',
      'cycle-b.js',
      'mixed.js',
    ] as const) {
      const text = imports[name].replace('v1', 'v2');
      expect([name, await app.edit(name, `${text}\nglobalThis.saved = '${name}';`)]).toEqual([
        name,
        [],
      ]);
    }
    // The state of a module that was not saved is still there, and its exports stay live.
    expect(app.show()).toBe(shown('v2', 2));
    expect(app.show()).toBe(shown('v2', 3));
  }, 30000);

  test('a new version reaches code that ran before it and code that runs after it', async () => {
    const app = await session(imports, options);
    const named = imports['named.js'].replace("'word'", "'WORD'");
    expect(await app.edit('named.js', named)).toEqual([]);
    expect(app.show()).toBe(shown('v1', 1, 'WORD'));
    expect(await app.edit('screen.js', imports['screen.js'].replace('v1', 'v2'))).toEqual([]);
    expect(app.show()).toBe(shown('v2', 2, 'WORD'));
    expect(await app.edit('named.js', imports['named.js'])).toEqual([]);
    expect(app.show()).toBe(shown('v2', 3));
  }, 30000);

  test('the bundle comes from an earlier server', async () => {
    const files = {
      'main.js': "import './screen';",
      'word.js': "export const word = 'word';",
      'common.cjs': "exports.common = 'common';",
      'screen.js': `import { word } from './word'; import { common } from './common.cjs';
        globalThis.show = () => ['v1', word, common].join(' ');`,
    };
    const app = await session(files, options);
    // The files of the next server are the same, but it finds them in another order.
    const next = await session(
      {
        ...files,
        'main.js': "import './first'; import './common.cjs'; import './screen';",
        'first.js': "globalThis.first = 'first';",
      },
      options,
    );
    const updates = await next.save('screen.js', files['screen.js'].replace('v1', 'v2'));
    expect(app.apply(updates)).toEqual([]);
    expect(app.show()).toBe('v2 word common');
  }, 30000);

  test('a new file in front of the others', async () => {
    const files = {
      'main.js': "import './screen';",
      'word.js': "export const word = 'word';",
      'common.cjs': "exports.common = 'common';",
      'screen.js': `import { word } from './word'; import { common } from './common.cjs';
        globalThis.show = () => ['v1', word, common, globalThis.first].join(' ');`,
    };
    const app = await session(files, options);
    app.write('first.js', "globalThis.first = 'first';");
    const main = "import './first'; import './screen';";
    expect(await app.edit('main.js', main, { otherModules: true })).toEqual([]);
    expect(app.show()).toBe('v1 word common first');
    // These two were printed before the file came.
    expect(await app.edit('word.js', "export const word = 'WORD';")).toEqual([]);
    expect(app.show()).toBe('v1 WORD common first');
    expect(await app.edit('screen.js', files['screen.js'].replace('v1', 'v2'))).toEqual([]);
    expect(app.show()).toBe('v2 WORD common first');
  }, 30000);

  test('the bundle names the path of a file once', async () => {
    const files = {
      'main.js': "import './one'; import './two';",
      'a/long/way/down/value.js': 'export const value = 1;',
      'one.js': "import { value } from './a/long/way/down/value'; globalThis.one = () => value;",
      'two.js': `import * as all from './a/long/way/down/value';
        globalThis.show = () =>
          [all.value, one(), require('./a/long/way/down/value').value].join(' ');`,
    };
    const app = await session(files, options);
    expect(app.show()).toBe('1 1 1');
    expect(app.code.split('a/long/way/down/value.js').length - 1).toBe(1);
  }, 30000);

  test('constants of another file are not copied', async () => {
    const config = (size: number, on: boolean, name: string) =>
      `export const size = ${size}, on = ${on}, name = '${name}', none = null;`;
    const files = {
      'main.js': "import './screen';",
      'config.js': config(1, false, 'a'),
      'barrel.js': "export { size as passed } from './config';",
      'screen.js': `import { size, on, name, none } from './config'; import { passed } from './barrel';
        globalThis.show = () => [size, size + 1, on ? 'on' : 'off', name, none, passed].join(' ');`,
    };
    const app = await session(files, options);
    expect(app.show()).toBe('1 2 off a  1');
    const saved = { accept: ['screen.js'] };
    expect(await app.edit('config.js', config(5, true, 'b'), saved)).toEqual([]);
    expect(app.show()).toBe('5 6 on b  5');
  }, 30000);

  test('new names in one file do not get in the way of the next file', async () => {
    const files = {
      'main.js': "import './screen';",
      'header.js': "export const Header = () => 'header';",
      'title.js': "const label = 'title'; export const Title = () => label;",
      'row.js': "export const label = 'row'; export default () => 'default row';",
      'screen.js': `import { Header } from './header'; import { Title } from './title';
        import Row, { label } from './row';
        globalThis.show = () => ['v1', Header(), Title(), Row(), label].join(' ');`,
    };
    const app = await session(files, options);
    expect(app.show()).toBe('v1 header title default row row');
    const header = `const label = 'new'; export const Extra = () => label;
      export default () => 'default header'; ${files['header.js']}`;
    expect(await app.edit('header.js', header)).toEqual([]);
    expect(await app.edit('screen.js', files['screen.js'].replace('v1', 'v2'))).toEqual([]);
    expect(app.show()).toBe('v2 header title default row row');
  }, 30000);

  test('a barrel sends its importers somewhere else', async () => {
    const files = {
      'main.js': "import './screen'; import './known';",
      'old.js': "export const Old = 'old'; export const Label = 'label';",
      'known.js': "export const Known = 'known';",
      'new.js': "export const New = 'new';",
      'common.cjs': "exports.Common = 'common';",
      'index.js': "export { Old as Button, Label } from './old';",
      // Only passes on what it gets itself.
      'ui.js': "export { Button as Main } from './index'; export * from './index';",
      'screen.js': `import { Button, Label } from './index'; import * as all from './index';
        import { Main, Button as again } from './ui';
        globalThis.show = () => [Button, Label, all.Button, Main, again].join(' ');`,
    };
    const app = await session(files, options);
    expect(app.show()).toBe('old label old old old');
    const label = "export { Label } from './old';";
    for (const [text, button, otherModules] of [
      [`export { Known as Button } from './known'; ${label}`, 'known'],
      ["export { Label as Button, Label } from './old';", 'label'],
      [`export const Button = 'own'; ${label}`, 'own'],
      [`export { New as Button } from './new'; ${label}`, 'new', true],
      [`import { Known } from './known'; export { Known as Button }; ${label}`, 'known', true],
      [`export { Common as Button } from './common.cjs'; ${label}`, 'common', true],
    ] as const) {
      const saved = { accept: ['screen.js'], otherModules };
      expect(await app.edit('index.js', text, saved)).toEqual([]);
      expect(app.show()).toBe(`${button} label ${button} ${button} ${button}`);
    }
  }, 30000);

  test('an export moves to another file behind a barrel', async () => {
    const stars = "export * from './one'; export * from './two';";
    const files = {
      'main.js': "import './screen';",
      'one.js': "export const moved = 'one'; export const one = 1;",
      'two.js': 'export const two = 2;',
      'index.js': `export { moved } from './one'; ${stars}`,
      'screen.js': `import { moved, one, two } from './index';
        globalThis.show = () => [moved, one, two].join(' ');`,
    };
    const app = await session(files, options);
    expect(app.show()).toBe('one 1 2');
    // While both files have it, the barrel says which one counts.
    for (const [name, text, shown] of [
      ['two.js', "export const moved = 'two'; export const two = 2;", 'one 1 2'],
      ['index.js', `export { moved } from './two'; ${stars}`, 'two 1 2'],
      ['one.js', 'export const one = 1;', 'two 1 2'],
      ['index.js', stars, 'two 1 2'],
      ['two.js', "export const moved = 'again'; export const two = 2;", 'again 1 2'],
    ] as const) {
      expect(await app.edit(name, text, { accept: ['screen.js'] })).toEqual([]);
      expect(app.show()).toBe(shown);
    }
  }, 30000);

  test('files whose variables only get other numbers are not part of an update', async () => {
    const file = (name: string, ...imports: string[]) =>
      `${imports.map((from) => `import './${from}';`).join('')}
        const same = '${name}'; reads.${name} = () => same;`;
    const files = {
      'main.js': "import './start'; import './a'; import './b';",
      'start.js':
        "globalThis.reads = {}; globalThis.show = () => 'abcd'.replace(/./g, (x) => reads[x]());",
      'a.js': file('a', 'c'),
      'b.js': file('b', 'd', 'c'),
      'c.js': file('c'),
      'd.js': file('d'),
    };
    const app = await session(files, options);
    expect(app.show()).toBe('abcd');
    // A file nobody accepts would load the page again.
    const saved = { accept: ['a.js'] };
    for (const text of [
      file('a'),
      file('a').replaceAll('same', 'other'),
      file('a'),
      file('a', 'c'),
      `const more = 1; ${file('a', 'd')}`,
    ]) {
      expect(await app.edit('a.js', text, saved)).toEqual([]);
      expect(app.show()).toBe('abcd');
    }
  }, 30000);

  test('a barrel passes on what the files behind it export now', async () => {
    const leaf = (...names: string[]) =>
      names.map((name) => `export const ${name} = '${name}';`).join('\n');
    const files = {
      'main.js': "import './user';",
      'leaf.js': leaf('one'),
      'barrel.js': "export * from './leaf';",
      'top.js': "export * from './barrel'; export * as inner from './barrel';",
      // A namespace that is handed on, and one that is required.
      'holder.js':
        "import * as all from './barrel'; const box = { all }; export const held = () => box.all;",
      'user.js': `import * as all from './barrel'; import * as top from './top';
        import { held } from './holder'; const required = require('./top');
        const names = (value) => Object.keys(value).sort().join('+');
        globalThis.show = () => [names(all), names(top), names(top.inner), names(held()),
          names(required), all.more, required.more].join(' ');`,
    };
    const app = await session(files, options);
    const shown = (names: string, more = '') => {
      const top = [...names.split('+'), 'inner'].sort().join('+');
      return [names, top, names, names, top, more, more].join(' ');
    };
    expect(app.show()).toBe(shown('one'));
    const saved = { accept: ['user.js'] };
    expect(await app.edit('leaf.js', leaf('one', 'more'), saved)).toEqual([]);
    expect(app.show()).toBe(shown('more+one', 'more'));
    // Renamed, and gone again.
    expect(await app.edit('leaf.js', leaf('one', 'other'), saved)).toEqual([]);
    expect(app.show()).toBe(shown('one+other'));
    expect(await app.edit('leaf.js', leaf('one'), saved)).toEqual([]);
    expect(app.show()).toBe(shown('one'));
  }, 30000);

  // Its names are only known once it has run.
  test('a barrel passes on what a CommonJS file behind it exports now', async () => {
    const common = (...names: string[]) =>
      names.map((name) => `exports.${name} = '${name}';`).join('\n');
    const barrel = (own: string) => `export * from './common.cjs'; export const own = '${own}';`;
    const files = {
      'main.js': "import './user';",
      'common.cjs': common('one', 'two'),
      'barrel.js': barrel('own'),
      'top.js': "export * from './barrel';",
      'holder.js':
        "import * as all from './barrel'; const box = { all }; export const held = () => box.all;",
      'user.js': `import * as all from './barrel'; import { one, own } from './barrel';
        import { one as passed } from './top';
        import { held } from './holder'; const required = require('./barrel');
        const show = (value) => Object.keys(value).sort().map((name) => value[name]).join('+');
        globalThis.show = () => [show(all), show(held()), show(required), one, own, passed,
          held().one].join(' ');`,
    };
    const app = await session(files, options);
    const shown = (all: string, one = 'one', own = 'own') =>
      [all, all, all, one, own, one, one].join(' ');
    expect(app.show()).toBe(shown('one+own+two'));
    const saved = { accept: ['user.js'] };
    // The barrel, twice, and then the file behind it.
    expect(await app.edit('barrel.js', barrel('OWN'), saved)).toEqual([]);
    expect(app.show()).toBe(shown('one+OWN+two', 'one', 'OWN'));
    expect(await app.edit('barrel.js', barrel('own'), saved)).toEqual([]);
    expect(app.show()).toBe(shown('one+own+two'));
    expect(await app.edit('common.cjs', common('one', 'three'), saved)).toEqual([]);
    expect(app.show()).toBe(shown('one+own+three'));
    const changed = "exports.one = 'ONE'; exports.two = 'two';";
    expect(await app.edit('common.cjs', changed, saved)).toEqual([]);
    expect(app.show()).toBe(shown('ONE+own+two', 'ONE'));
    expect(await app.edit('barrel.js', barrel('OWN'), saved)).toEqual([]);
    expect(app.show()).toBe(shown('ONE+OWN+two', 'ONE', 'OWN'));
  }, 30000);

  test('a file behind a barrel gets another ending', async () => {
    const files = {
      'main.js': "import './user';",
      'leaf.js': "export const one = 'js';",
      'barrel.js': "export * from './leaf';",
      'user.js': `import * as all from './barrel'; import { one } from './barrel';
        globalThis.show = () => [one, all.one].join(' ');`,
    };
    const app = await session(files, options);
    expect(app.show()).toBe('js js');
    // The barrel exports the same names, but it reads them from another module: this ending is
    // looked for first.
    const added = { accept: ['user.js'], otherModules: true };
    expect(await app.edit('leaf.ts', "export const one: string = 'ts';", added)).toEqual([]);
    expect(app.show()).toBe('ts ts');
  }, 30000);

  test('new and dropped files do not start the app over', async () => {
    const runs = (name: string) => `globalThis.ran = (globalThis.ran || '') + ' ${name}';`;
    /** Shows what it imports, the state of a file nobody saves, and which modules ran since. */
    const screen = (version: string, use = "''", code = '') => `${code}
      import { add, label } from './state'; ${runs('screen')}
      globalThis.show = () => {
        const seen = ['${version}', label, add(), ${use}].join();
        // React Native runs a file when something of it is used first.
        const ran = globalThis.ran.split(' ').sort().join(' ');
        globalThis.ran = '';
        return seen + ran;
      };`;
    // The new file declares names that are taken already.
    const extra = (text: string) =>
      `const label = '${text}'; export { label }; export const add = 1; ${runs('extra')}`;
    const files = {
      'main.js': `import './screen'; ${runs('main')}`,
      'state.js': `export const label = 'state'; let count = 0; export const add = () => ++count;
        ${runs('state')}`,
      'screen.js': screen('v1'),
    };
    const app = await session(files, options);
    expect(app.show()).toBe('v1,state,1, main screen state');
    const added = { otherModules: true, accept: ['screen.js'] };
    const saved = { accept: ['screen.js'] };

    app.write('extra.js', extra('extra'));
    const withExtra = "import { label as extra } from './extra';";
    expect(await app.edit('screen.js', screen('v2', 'extra', withExtra), added)).toEqual([]);
    expect(app.show()).toBe('v2,state,2,extra extra screen');
    // From now on it is a file like any other.
    expect(await app.edit('extra.js', extra('again'), saved)).toEqual([]);
    expect(app.show()).toBe('v2,state,3,again extra screen');

    // The first CommonJS file of the app.
    app.write('old.cjs', `exports.word = 'old'; ${runs('old')}`);
    const withOld = `${withExtra} import old, { word } from './old.cjs'; export * from './old.cjs';`;
    const useOld = '[extra, old.word, word]';
    expect(await app.edit('screen.js', screen('v3', useOld, withOld), added)).toEqual([]);
    expect(app.show()).toBe('v3,state,4,again,old,old old screen');

    // Files that nobody imports any more, and one that comes back.
    expect(await app.edit('screen.js', screen('v4'), added)).toEqual([]);
    expect(app.show()).toBe('v4,state,5, screen');
    app.forget('extra.js');
    expect(await app.edit('screen.js', screen('v5', 'extra', withExtra), added)).toEqual([]);
    expect(app.show()).toBe('v5,state,6,again extra screen');
  }, 30000);

  test('import() in a new version, and of one', async () => {
    const value = (text: string) =>
      `export const value = '${text}'; (globalThis.ran ||= []).push(value);`;
    const screen = (version: string, more = '') => `const files = {
        later: () => import('./later'),
        never: () => import('./never'),
        broken: () => import('./broken'),
        outside: () => import('outside'),
        ${more}
      };
      globalThis.load = (name) => files[name]().then(
        (m) => ['${version}', m.value, ...(m.default ? [m.default.value] : [])].join(' '),
        (error) => '${version} failed: ' + error.message,
      );`;
    const files = {
      'main.js': "import './screen';",
      'screen.js': screen('v1'),
      'later.js': value('one'),
      'never.js': value('never'),
      'broken.js': "throw new Error('broken');",
    };
    const app = await session(files, { ...options, external: ['outside'] });
    const load = (name: string) => app.run(`load('${name}')`) as Promise<string>;
    const ran = () => app.run('(globalThis.ran || []).splice(0).join()') as string;
    const accept = ['screen.js'];

    expect(ran()).toBe('');
    expect(await load('later')).toBe('v1 one');
    expect(ran()).toBe('one');
    expect(await load('outside')).toStartWith('v1 failed');

    expect(await app.edit('screen.js', screen('v2'), { accept })).toEqual([]);
    expect(await load('later')).toBe('v2 one');
    expect(ran()).toBe('');
    expect(await load('outside')).toStartWith('v2 failed');

    // A file that was loaded, one that nobody loaded yet, and one that cannot be loaded.
    expect(await app.edit('later.js', value('two'), { accept })).toEqual([]);
    expect(await app.edit('never.js', value('changed'), { accept })).toEqual([]);
    expect(ran()).toBe('');
    expect(await load('later')).toBe('v2 two');
    expect(await load('never')).toBe('v2 changed');
    expect(ran()).toBe('two,changed');
    for (let i = 0; i < 2; i++) expect(await load('broken')).toBe('v2 failed: broken');
    expect(await app.edit('broken.js', value('fixed'), { accept })).toEqual([]);
    expect(await load('broken')).toBe('v2 fixed');

    // New files, one of them the first CommonJS file of the app.
    app.write('added.js', value('added'));
    app.write('common.cjs', "exports.value = 'common';");
    const more = "added: () => import('./added'), common: () => import('./common.cjs'),";
    const added = { accept, otherModules: true };
    expect(await app.edit('screen.js', screen('v3', more), added)).toEqual([]);
    expect(await load('added')).toBe('v3 added');
    expect(await load('common')).toBe('v3 common common');
    const other = "exports.value = 'other';";
    expect(await app.edit('common.cjs', other, { accept })).toEqual([]);
    expect(await load('common')).toBe('v3 other other');
    if (options === web) {
      const waits = `await new Promise((done) => setTimeout(done)); ${value('waited')}`;
      expect(await app.edit('later.js', waits, { accept })).toEqual([]);
      expect(await load('later')).toBe('v3 waited');
    }
  }, 30000);
});
