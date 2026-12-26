import { describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

async function run(files: Record<string, string>, ...options: string[]) {
  const fixture = await createFixture(files);
  try {
    const built = await runZntcInDir(fixture.dir, [
      '--bundle',
      'entry.js',
      '--define:__DEV__=false',
      ...options,
      '-o',
      'out.js',
    ]);
    expect(built.exitCode, built.stderr).toBe(0);
    const child = spawnSync('node', ['-e', "globalThis.global = globalThis; require('./out.js')"], {
      cwd: fixture.dir,
      encoding: 'utf8',
    });
    const code = await Bun.file(join(fixture.dir, 'out.js')).text();
    return { output: child.stderr + child.stdout, code };
  } finally {
    await fixture.cleanup();
  }
}

const RN = '--platform=react-native';
const VALUES =
  'export let count = 1; export function next() { return ++count; } export default "default";';

describe('a module has one namespace object', () => {
  const files = {
    'values.js': VALUES,
    'one.js':
      "import * as values from './values.js'; export const one = values; export const key = 'count'; export const read = () => values[key] + values.next();",
    'two.js': "import * as values from './values.js'; export const two = values;",
    'four.js':
      "import text, * as values from './values.js'; const local = (values) => values; export const four = local(values); export { text, values };",
    'entry.js': `
      const { one, read } = require('./one.js');
      const { two } = require('./two.js');
      const { four, text, values } = require('./four.js');
      console.log([two, four, values].map((other) => other === one).join(), text, read(), one.count, one.missing, Object.keys(one).join());
    `,
  };
  test.each([
    ['React Native', [RN]],
    ['React Native, minified', [RN, '--minify']],
    ['Node', ['--platform=node', '--format=cjs']],
    ['a browser, es5', ['--format=iife', '--target=es5']],
  ])('%s', async (_name, options) => {
    expect((await run(files, ...options)).output).toBe(
      'true,true,true default 3 2 undefined count,default,next\n',
    );
  });
});

describe('require() returns the same object each time', () => {
  test.each([[[RN]], [[RN, '--minify']]])('%j', async (options) => {
    const files = {
      'values.js': VALUES,
      'legacy.js': 'exports.name = "legacy"; exports.late = undefined;',
      'plain.js': "import legacy, * as all from './legacy.js'; export const plain = [legacy, all];",
      'other.js': "import legacy, * as all from './legacy.js'; export const other = [legacy, all];",
      'entry.js': `
        const a = require('./values.js');
        const b = require('./values.js');
        a.next();
        const { plain } = require('./plain.js');
        const { other } = require('./other.js');
        console.log(a === b, b.count, a.default, a.__esModule, plain[0] === other[0], plain[1] === other[1], plain[1].name, plain[1].default === plain[0]);
      `,
    };
    expect((await run(files, ...options)).output).toBe(
      'true 2 default true true true legacy true\n',
    );
  });

  // The object exists before the module has added all of its exports.
  test('in a cycle', async () => {
    const { output } = await run(
      {
        'first.js':
          "exports.early = 1; const second = require('./second.js'); exports.late = 2; exports.second = second;",
        'second.js':
          "import * as first from './first.js'; export const early = first.early; export const late = () => first.late;",
        'entry.js':
          "import * as first from './first.js'; console.log(first.second.early, first.second.late(), first.late, Object.keys(first).sort().join());",
      },
      RN,
    );
    expect(output).toBe('1 2 2 default,early,late,second\n');
  });
});

describe('the start of a module', () => {
  // Only the JS API reports the errors of a module to ErrorUtils by default.
  test('a dependency is started without a function of its own', async () => {
    const fixture = await createFixture({
      'bad.js': 'log.push("bad"); throw new Error("broken");',
      'good.js': 'log.push("good"); export const good = 1;',
      'entry.js': `
        globalThis.log = [];
        globalThis.ErrorUtils = { reportFatalError: (error) => log.push(error.message) };
        require('./body.js');
        console.log(log.join());
      `,
      'body.js': "import './bad.js'; import { good } from './good.js'; log.push('body' + good);",
    });
    try {
      const core = join(import.meta.dir, '../../../packages/core/index.ts');
      const options = { entryPoints: ['entry.js'], platform: 'react-native', write: false };
      const script = `import { build } from ${JSON.stringify(core)};
        const result = await build(${JSON.stringify(options)});
        if (result.errors.length) throw new Error(JSON.stringify(result.errors));
        console.log(result.outputFiles[0].text);`;
      const built = spawnSync('bun', ['-e', script], { cwd: fixture.dir, encoding: 'utf8' });
      expect(built.stderr).toBe('');
      expect(built.stdout).toContain('reportFatalError');
      expect(built.stdout).not.toMatch(/__zntc_guarded\(\s*(function|\()/);
      const child = spawnSync('node', ['-e', built.stdout], { cwd: fixture.dir, encoding: 'utf8' });
      expect(child.stderr + child.stdout).toBe('bad,broken,good,body1\n');
    } finally {
      await fixture.cleanup();
    }
  });

  test('the helpers of lowered code are ready without a start', async () => {
    const { output, code } = await run(
      {
        'base.js': 'export class Base { name = "base"; static make() { return new this(); } }',
        'derived.js':
          "import { Base } from './base.js'; export class Derived extends Base { constructor() { super(); this.kind = 'derived'; } }",
        'entry.js': `
          import { Derived } from './derived.js';
          async function main() { const { name, kind } = await Derived.make(); console.log(name, kind); }
          main();
        `,
      },
      RN,
    );
    expect(output).toBe('base derived\n');
    expect(code).toContain('__extends');
    expect(code).not.toMatch(/init_(extends|class_call_check|call_super|public_field|async)\b/);
  });
});
