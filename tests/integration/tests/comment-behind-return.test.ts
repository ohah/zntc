import { expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// A line break behind `return` ends the statement, also one inside a comment.
test('a comment of several lines in front of the value of an arrow function', async () => {
  const fixture = await createFixture({
    'entry.mjs': `const call = () =>
  /* one
     two */ value();
const object = () =>
  /* one
     two */ ({ a: 1, b: 2 });
const line = () =>
  // one
  value();
const kept = () => /* one line */ value();
function value() { return 7; }
console.log(call(), JSON.stringify(object()), line(), kept());`,
  });
  try {
    for (const flags of [
      [],
      ['--target=es5'],
      ['--bundle', '--target=es5'],
      ['--bundle', '--minify'],
    ]) {
      const out = join(fixture.dir, 'out.mjs');
      const built = await runZntc([join(fixture.dir, 'entry.mjs'), ...flags, '-o', out]);
      expect(built.exitCode, built.stderr).toBe(0);
      expect((await runNode(out)).stdout, flags.join(' ')).toBe('7 {"a":1,"b":2} 7 7');
    }
  } finally {
    await fixture.cleanup();
  }
});
