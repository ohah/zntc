import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// 아무도 쓰지 않는 코드만 읽는 import. 그 코드가 빠지면 `const` 의 초기화 여부를 담는 변수도 함께 빠진다.
const readers: Record<string, string> = {
  function: 'function unused() { return READ; }',
  'exported function': 'export function unused() { return READ; }',
  class: 'class Unused { get() { return READ; } }',
  'class with fields': 'class Unused { field = READ; static make() { return READ; } }',
  'class expression': 'const Unused = class { get() { return READ; } };',
  arrow: 'const unused = () => READ;',
  'default export': 'export default function () { return READ; }',
  'default class': 'export default class { get() { return READ; } }',
  'chain of two': 'const first = () => READ; function second() { return first(); }',
  generator: 'function* unused() { yield READ; } async function later() { return READ; }',
};
const imports: Record<string, [string, string]> = {
  named: ["import { helper } from './FILE';", 'helper()'],
  renamed: ["import { helper as other } from './FILE';", 'other()'],
  default: ["import helper from './FILE';", 'helper.name'],
  namespace: ["import * as all from './FILE';", 'all.helper()'],
  'namespace as a value': ["import * as all from './FILE';", 'Object.keys(all)'],
  'through a barrel': ["import { helper } from './BARREL';", 'helper()'],
  class: ["import { Kept } from './FILE';", 'new Kept()'],
};
const helper = `export const helper = () => 1; export class Kept {} export let count = 0; const main = () => 2; export default main;`;

// 프로그램마다 자기 helper 파일이 있다. 다른 곳에서 쓰이는 파일이면 빠지지 않는다.
const files: Record<string, string> = {};
const programs = Object.entries(imports).flatMap(([kind, [statement, read]]) =>
  Object.entries(readers).map(([name, code], at) => {
    const own = `${kind.replaceAll(' ', '-')}${at}`;
    files[`${own}/helper.js`] = helper;
    files[`${own}/barrel.js`] = "export * from './helper.js';";
    files[`${own}/lib.js`] =
      `${statement.replace('FILE', 'helper.js').replace('BARREL', 'barrel.js')} ${code.replaceAll('READ', read)} export const value = '${kind}, ${name}';`;
    return own;
  }),
);
files['entry.js'] = [
  ...programs.map((own, at) => `import { value as v${at} } from './${own}/lib.js';`),
  `console.log([${programs.map((_, at) => `v${at}`).join()}].join('\\n'));`,
].join('\n');

describe('imports that only unused code reads', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  for (const args of [
    ['--target=es5'],
    ['--target=es5', '--minify'],
    ['--platform=react-native'],
    ['--platform=react-native', '--minify'],
    ['--target=es5', '--minify', '--splitting'],
  ])
    test(args.join(' '), async () => {
      const fixture = await createFixture({ ...files, 'package.json': '{"type":"module"}' });
      cleanup = fixture.cleanup;
      const entry = join(fixture.dir, 'entry.js');
      const split = args.includes('--splitting');
      const out = join(fixture.dir, split ? 'out/entry.js' : 'out.cjs');
      const built = await runZntc([
        '--bundle',
        entry,
        ...args,
        ...(split
          ? ['--format=esm', '--outdir', join(fixture.dir, 'out')]
          : ['--format=iife', '-o', out]),
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      const ran = await runNode(out);
      expect(ran.stdout, ran.stderr).toBe((await runNode(entry)).stdout);
    });
});
