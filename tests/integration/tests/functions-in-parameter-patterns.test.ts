import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// 매개변수 패턴의 기본값은 패턴이 풀리기 전에 이미 낮춰져 있다. 그 안의 함수도 자기 매개변수를 낮추므로 두 번
// 낮추면 안 된다.
const values = {
  default: '(x = 1) => x',
  pattern: '({ x } = { x: 2 }) => x',
  'pattern with a default': '({ x = 3, ...rest } = {}) => [x, rest]',
  rest: '(...x) => x.length',
  array: '([x = 4] = []) => x',
  nested: '({ g = (y = 5) => y } = {}) => g()',
  function: 'function named(x = 6) { return [x, typeof named, arguments.length]; }',
  generator: 'function* (x = 7) { yield x; }',
  'async function': 'async (x = 8) => x',
  class:
    'class { static make(x = 9) { return [x, new this().own]; } own = ((z = 1) => z)(); }.make.bind(class { own = 2; })',
  object: '({ m(x = 10) { return x; }, n: (x = 11) => x }).m',
};
const patterns: Record<string, (value: string) => [string, string]> = {
  object: (value) => [`{ f = ${value} }`, '{}'],
  'object with a default': (value) => [`{ f = ${value} } = {}`, ''],
  array: (value) => [`[f = ${value}]`, '[]'],
  'nested pattern': (value) => [`{ a: { f = ${value} } = {} }`, '{}'],
  renamed: (value) => [`{ a: f = ${value}, ...others }`, '{ b: 1 }'],
  'behind another': (value) => [`first = 1, { ['a' + first]: f = ${value} } = {}`, ''],
  given: (value) => [`{ f = ${value} }`, '{ f: () => 0 }'],
};
const functions: Record<string, (parameters: string, given: string) => string> = {
  function: (parameters, given) => `(function (${parameters}) { return call(f); })(${given})`,
  arrow: (parameters, given) => `((${parameters}) => call(f))(${given})`,
  method: (parameters, given) =>
    `new (class { m(${parameters}) { return call(f); } })().m(${given})`,
  constructor: (parameters, given) =>
    `new (class { constructor(${parameters}) { this.f = call(f); } })(${given}).f`,
  async: (parameters, given) => `(async (${parameters}) => call(f))(${given})`,
  generator: (parameters, given) =>
    `(function* (${parameters}) { yield call(f); })(${given}).next().value`,
};
const lines = [
  "const call = (f) => { const made = f(); return typeof made?.next === 'function' ? [...made] : made; };",
  '(async () => {',
];
for (const form of Object.values(functions))
  for (const pattern of Object.values(patterns))
    for (const value of Object.values(values))
      lines.push(`console.log(${lines.length}, JSON.stringify(await ${form(...pattern(value))}));`);
lines.push('})();');

describe('functions in the defaults of parameter patterns', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  test.each(['es5', 'es2015', 'es2017', 'react-native'])('%s', async (target) => {
    const fixture = await createFixture({ 'entry.js': lines.join('\n') });
    cleanup = fixture.cleanup;
    const entry = join(fixture.dir, 'entry.js');
    const expected = (await runNode(entry)).stdout;
    const kind = target === 'react-native' ? '--platform=react-native' : `--target=${target}`;
    for (const args of [[], ['--minify', '--keep-names']]) {
      const out = join(fixture.dir, 'out.cjs');
      const built = await runZntc(['--bundle', entry, kind, '--format=iife', '-o', out, ...args]);
      expect(built.exitCode, built.stderr).toBe(0);
      const ran = await runNode(out);
      expect(ran.stdout, ran.stderr).toBe(expected);
    }
  });
});
