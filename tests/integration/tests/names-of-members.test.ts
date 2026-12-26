import { expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntcInDir } from './helpers';

// 메서드와 필드의 이름은 변수를 읽는 것이 아니다. 압축하면 `module() {}` 이 래퍼의 매개변수 이름(`$m() {}`)이 되어 부를 수
// 없었고, `undefined() {}` 는 `void 0() {}` 이 되어 번들 전체가 문법 오류였다.
const members = `
  class Names {
    module() { return 'method'; }
    get exports() { return 'getter'; }
    static module() { return 'static'; }
    static exports = 'field';
    undefined() { return 'undefined'; }
    static undefined = 'static undefined';
    *require() { yield 'generator'; }
  }
  const object = {
    module() { return 'method'; },
    get exports() { return 'getter'; },
    undefined() { return 'undefined'; },
    async require() {},
  };
  const names = new Names();
  console.log(names.module(), names.exports, Names.module(), Names.exports, names.undefined(), Names.undefined, ...names.require());
  console.log(object.module(), object.exports, object.undefined(), Object.keys(object).join());`;
const printed =
  'method getter static field undefined static undefined generator\nmethod getter undefined module,exports,undefined,require';

for (const [file, code] of [
  ['entry.cjs', `${members}\nmodule.exports = { own: typeof exports };`],
  ['entry.mjs', `${members}\nexport const own = undefined;`],
]) {
  test.each([
    ['--format=cjs', '--platform=node'],
    ['--format=cjs', '--platform=node', '--minify'],
    ['--format=iife', '--minify', '--target=es5'],
    ['--format=iife', '--minify', '--platform=react-native'],
  ])(`${file} %p %p %p`, async (...options) => {
    const fixture = await createFixture({ [file!]: code! });
    try {
      const args = ['--bundle', file!, '-o', 'out.cjs', ...options.filter(Boolean)];
      const built = await runZntcInDir(fixture.dir, args);
      expect(built.exitCode, built.stderr).toBe(0);
      expect((await runNode(join(fixture.dir, 'out.cjs'))).stdout).toBe(printed);
    } finally {
      await fixture.cleanup();
    }
  });
}
