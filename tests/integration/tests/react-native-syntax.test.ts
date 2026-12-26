// Every supported Hermes runs arrow functions and generators as specified, and none runs let and const
// that way: a closure in a loop sees the last value, and an early read is no error (DECISIONS D113).
import { expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

const PROGRAM = `
  const table = { first: globalThis.flag ? () => 1 : (a, b = a) => a + b, second() { return this === table; }, third: 3 };
  function outer() { return [1, 2].map((n) => n + this.base + arguments.length); }
  function* count(limit) { try { for (let i = 0; i < limit; i++) { const got = yield i; if (got) i = got; } } finally { yield 'closed'; } }
  const steps = count(9); const seen = [steps.next().value, steps.next(3).value, steps.return('end').value, steps.next().value];
  const late = []; for (let i = 0; i < 3; i++) late.push(() => i);
  const early = () => { try { return unready; } catch (e) { return e.name; } }; const before = early(); let unready = 'ready';
  let made; try { new table.first(); made = 'made'; } catch (e) { made = e.name; }
  async function wait() { const parts = []; for (const part of count(2)) parts.push(await part); return parts; }
  wait().then((parts) => console.log(JSON.stringify([Object.keys(table), table.first(2), table.second(), outer.call({ base: 1 }, 0, 0),
    seen, late.map((f) => f()), before, early(), made, parts, Object.prototype.toString.call(steps)])));`;

test.each([[[]], [['--minify']], [['--rn-version=0.79']], [['--rn-version=0.84', '--minify']]])(
  'arrow functions and generators stay, let and const do not: %p',
  async (args) => {
    const fixture = await createFixture({ 'index.js': PROGRAM });
    try {
      const execute = (file: string) => {
        const child = spawnSync('node', [file], { cwd: fixture.dir, encoding: 'utf8' });
        return child.stderr + child.stdout;
      };
      const built = await runZntcInDir(fixture.dir, [
        '--bundle',
        'index.js',
        '--platform=react-native',
        ...args,
        '-o',
        'out.js',
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      const expected = execute('index.js');
      expect(expected).toContain('["first","second","third"],4,true,[4,5]');
      expect(execute('out.js')).toBe(expected);
      const code = await Bun.file(join(fixture.dir, 'out.js')).text();
      expect(code).toMatch(/function ?\*/);
      expect(code).toMatch(/=> ?[\w$]+ ?\+ ?[\w$]+/);
      expect(code).not.toMatch(/\b(let|const) /);
    } finally {
      await fixture.cleanup();
    }
  },
);
