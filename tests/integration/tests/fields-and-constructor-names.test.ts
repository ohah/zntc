import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// 필드의 값은 생성자 안으로 옮겨지므로, 생성자의 이름이 그 값이 읽는 이름과 같으면 생성자 쪽 이름을 바꾼다.
// 그 이름이 생성자에서 어떤 꼴로 쓰이든 (`{ v }`, 구조 분해, 대입) 따라 바뀌어야 한다.
const bindings: Record<string, [string, string]> = {
  parameter: ['v', ''],
  'parameter pattern': ['{ v }', ''],
  'parameter with a default': ['v = 1', ''],
  'rest parameter': ['...v', ''],
  const: ['', 'const v = [2];'],
  'pattern with a default': ['', 'const { v = 3 } = {};'],
  'variable of a block': ['', '{ const v = 4; this.inner = { v }; } const v = 5;'],
  function: ['', 'function v() { return v.name; }'],
};
const uses = {
  'short property': 'this.c = { v };',
  property: 'this.c = { v: v, w: [v] };',
  'short property in functions':
    'this.c = (() => ({ v }))(); this.d = function () { return { v, ...{ v } }; }.call();',
  'pattern of an assignment': 'let w; ({ v: w } = { v }); [w] = [v]; this.c = w;',
  'template and typeof': 'this.c = `${typeof v}`; this.d = [{ v }.v === v];',
};
const values = {
  'the name': 'v',
  'a function': '() => ({ v })',
  'a property': '() => other.v',
  both: '[v, other.v, { v }, { v: 1 }]',
};

describe('names of a constructor that a field reads, too', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  const lines = [
    "const v = 'outer', other = { v: 'property' }, show = (x) => JSON.stringify(x, (_, y) => (typeof y === 'function' ? 'f:' + JSON.stringify(y()) : y));",
  ];
  for (const [parameters, declared] of Object.values(bindings))
    for (const use of Object.values(uses))
      for (const value of Object.values(values))
        for (const base of ['', ' extends Object'])
          lines.push(
            `{ class A${base} { constructor(${parameters}) { ${base && 'super();'} ${declared} ${use} } m = ${value}; #p = ${value}; p() { return this.#p; } } const a = new A({ v: 1 }); console.log(show(a), show(a.p())); }`,
          );

  test.each(['es5', 'es2015', 'es2017', 'es2019', 'es2020', 'es2021', 'es2022', 'react-native'])(
    '%s',
    async (target) => {
      const fixture = await createFixture({ 'entry.js': lines.join('\n') });
      cleanup = fixture.cleanup;
      const entry = join(fixture.dir, 'entry.js');
      const out = join(fixture.dir, 'out.cjs');
      const kind = target === 'react-native' ? '--platform=react-native' : `--target=${target}`;
      const built = await runZntc(['--bundle', entry, kind, '--format=iife', '-o', out]);
      expect(built.exitCode, built.stderr).toBe(0);
      const ran = await runNode(out);
      expect(ran.stdout, ran.stderr).toBe((await runNode(entry)).stdout);
    },
  );
});
