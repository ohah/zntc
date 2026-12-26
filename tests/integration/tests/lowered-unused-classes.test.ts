import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// 낮춘 클래스는 함수 호출이라 부작용으로 보였고, 아무도 쓰지 않는 클래스가 ES5 출력에 모두 남았다.
// React Native 는 함수도 빼지 않으므로 여기서 보지 않는다.
const files = {
  'entry.js': `import { value, Used } from './lib.js'; import './effects.js'; console.log(value, new Used().m(), new Used() instanceof Used, globalThis.log.join());`,
  'lib.js': `
    import { helper } from './helper.js';
    class Plain { m() { return 'GONE'; } }
    class Rich { field = 'GONE'; #own = 'GONE'; static made = 'GONE'; constructor(a = 1) { this.a = a; } get x() { return this.#own + helper(); } static s() { return 'GONE'; } }
    class Child extends Rich { m() { return 'GONE' + super.x; } }
    const expression = class { m() { return 'GONE'; } };
    export class Exported { m() { return 'GONE'; } }
    export class Used { m() { return 'used'; } }
    export const value = 1;`,
  'helper.js': `export const helper = () => 'GONE';`,
  'effects.js': `
    const log = (globalThis.log = []);
    class Static { static made = log.push('static field'); }
    class Block { static { log.push('static block'); } }
    class Key { [log.push('key')]() {} }
    class Base extends (log.push('base'), Object) {}`,
};

describe('classes that nobody uses', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  for (const args of [
    ['--target=es5', '--format=iife'],
    ['--target=es5', '--format=esm'],
    ['--target=es5', '--format=iife', '--minify'],
  ]) {
    test(`are left out, ${args.join(' ')}`, async () => {
      const fixture = await createFixture({ ...files, 'package.json': '{"type":"module"}' });
      cleanup = fixture.cleanup;
      const out = join(fixture.dir, args.includes('--format=esm') ? 'out.mjs' : 'out.cjs');
      const built = await runZntc(['--bundle', join(fixture.dir, 'entry.js'), '-o', out, ...args]);
      expect(built.exitCode, built.stderr).toBe(0);
      expect((await runNode(out)).stdout).toBe('1 used true static field,static block,key,base');
      expect(await Bun.file(out).text()).not.toContain('GONE');
    });
  }

  // 최상위의 쓰지 않는 클래스는 오류와 함께 사라진다(D109). 함수·블록·try 안의 클래스는 실행되는 코드라, 만들 때
  // 오류가 나거나 무언가를 부를 수 있으면 남는다.
  const running = `
    const Base = 0, seen = [], outer = { get key() { seen.push('getter'); return 'k'; } };
    const attempt = (name, run) => { try { run(); seen.push(name + ' none'); } catch (error) { seen.push(name + ' ' + error.name); } };
    try { class C extends Base {} } catch (error) { seen.push('try ' + error.name); }
    try { const C = class extends Base {}; } catch (error) { seen.push('expression ' + error.name); }
    { let error; try { { class C extends Base {} } } catch (caught) { error = caught; } seen.push('block ' + error?.name); }
    attempt('function', () => { class C extends Base {} });
    attempt('own name', () => { class C { [C.x]() {} } });
    attempt('own base', () => { class C extends C {} });
    attempt('getter in a key', () => { class C { [outer.key]() {} } });
    attempt('getter in a value', () => { class C { static made = outer.key; } });
    attempt('proxy', () => { class C extends new Proxy(class {}, { get(t, k) { seen.push(String(k)); return t[k]; } }) {} });
    attempt('quiet', () => { class C { a = 1; #b = 'GONE'; static made = 'GONE'; m() { return this.#b; } } });
    console.log(seen.join());`;

  for (const args of [
    ['--target=es5'],
    ['--target=es5', '--minify'],
    ['--target=es2015', '--minify'],
    ['--platform=react-native', '--minify'],
  ]) {
    test(`stay in code that runs when they can fail, ${args.join(' ')}`, async () => {
      const fixture = await createFixture({ 'entry.js': running });
      cleanup = fixture.cleanup;
      const entry = join(fixture.dir, 'entry.js');
      const out = join(fixture.dir, 'out.cjs');
      const built = await runZntc(['--bundle', entry, '--format=iife', '-o', out, ...args]);
      expect(built.exitCode, built.stderr).toBe(0);
      expect((await runNode(out)).stdout).toBe((await runNode(entry)).stdout);
      if (args.join() === '--target=es5,--minify')
        expect(await Bun.file(out).text()).not.toContain('GONE');
    });
  }
});
