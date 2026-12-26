import { afterEach, describe, expect, test } from 'bun:test';
import { readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import { OUTPUT_LAYOUTS, buildAndRunEntries, createFixture, runNode } from './helpers';

// 다른 청크의 이름공간을 쓰는 청크는 그 모듈의 이름을 모두 가져왔다. 쓰는 것은 하나뿐이어도 목록은 수백 개였다.
const names = Array.from({ length: 20 }, (_, i) => `name${i}`);
const files = {
  'package.json': '{"type":"module"}',
  'many.js': names.map((name, i) => `export const ${name} = () => ${i};`).join(' '),
  'more.js':
    "export * from './many.js'; export * as inner from './many.js'; export let n = 0; export const up = () => ++n;",
  'barrel.js':
    "import * as more from './more.js'; export { more }; export * as many from './many.js';",
  // 모든 이름을 쓰는 엔트리가 있어서 이름들이 공유 청크에 남는다.
  'all.js':
    "import * as many from './many.js'; import { more } from './barrel.js'; globalThis.all = [many, more]; console.log('all');",
};
const readers: Record<string, [string, string[]]> = {
  'members of import *': [
    "import * as many from './many.js'; console.log(many.name1(), many.name2());",
    ['name1', 'name2'],
  ],
  'members of an exported namespace': [
    "import { more } from './barrel.js'; console.log(more.name3(), more.up(), more.n);",
    ['name3', 'up', 'n'],
  ],
  'a namespace in a namespace': [
    "import * as more from './more.js'; console.log(more.inner.name4());",
    ['name4'],
  ],
  'the whole namespace': [
    "import * as many from './many.js'; console.log(Object.keys(many).length, many.name5(), many === globalThis.all?.[0]);",
    [],
  ],
  'a computed member': [
    "import { many } from './barrel.js'; const key = 'name' + 6; console.log(many[key](), many.name7());",
    [],
  ],
  'a changing value': [
    "import * as more from './more.js'; more.up(); const all = more; console.log(more.n, all.n);",
    [],
  ],
};

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('a chunk imports from a namespace of another chunk', () => {
  for (const [name, [code, expectedNames]] of Object.entries(readers)) {
    test(`${name}: only what it reads`, async () => {
      const fixture = await createFixture({ ...files, 'main.js': code });
      cleanup = fixture.cleanup;
      const expected = (await runNode(join(fixture.dir, 'main.js'))).stdout;
      for (const [layout, format] of OUTPUT_LAYOUTS) {
        if (layout !== 'splitting') continue;
        for (const args of [[], ['--minify'], ['--target=es5']]) {
          const actual = await buildAndRunEntries(
            fixture.dir,
            ['main.js', 'all.js'],
            [layout, format],
            args,
          );
          expect(actual, [format, ...args].join(' ')).toEqual([expected, 'all']);
        }
      }
      const out = readdirSync(fixture.dir).filter((file) => file.startsWith('out-'));
      const plain = out
        .map((folder) => readFileSync(join(fixture.dir, folder, 'main.js'), 'utf8'))
        .find((text) => /^import \{[^}]*\} from/m.test(text) && text.includes('console.log'))!;
      const imported = [...plain.matchAll(/^import \{([^}]*)\} from/gm)]
        .flatMap((match) => match[1]!.split(','))
        .map((specifier) => specifier.trim().split(' as ')[0]!)
        .filter((specifier) => !specifier.endsWith('_ns'));
      expect(imported.toSorted()).toEqual(expectedNames.toSorted());
    }, 60_000);
  }
});
