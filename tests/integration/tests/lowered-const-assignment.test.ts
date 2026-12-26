import { expect, test } from 'bun:test';
import { createFixture, runNode, runZntcInDir } from './helpers';
import { join } from 'node:path';

const SOURCE = `
const results = [];
const attempt = (run) => { try { results.push(run()); } catch (error) { results.push(error.name); } };
const top = 1;
attempt(() => { top = 2; return 'changed'; });
attempt(() => { const x = 1; x++; return x; });
attempt(() => { const x = 1; const set = () => ([x] = [2]); set(); return x; });
attempt(() => { const { x } = { x: 1 }; if (x) x += 1; return x; });
attempt(() => { for (const x of [1]) x = 2; return 'changed'; });
attempt(() => { let x = 1; x = 2; return x; });
console.log(results.join(), top);
`;

// The error may not depend on whether the bundle is minified.
test.each([
  ['es5', ['--target=es5']],
  ['es5, minified', ['--target=es5', '--minify']],
  ['React Native', ['--platform=react-native']],
  ['React Native, minified', ['--platform=react-native', '--minify']],
  ['es2015', ['--target=es2015']],
])('an assignment to a constant throws after lowering: %s', async (_name, args) => {
  const fixture = await createFixture({ 'entry.js': "import './values.js';", 'values.js': SOURCE });
  try {
    const built = await runZntcInDir(fixture.dir, [
      '--bundle',
      'entry.js',
      ...args,
      '-o',
      'out.js',
    ]);
    expect(built.exitCode, built.stderr).toBe(0);
    const result = await runNode(join(fixture.dir, 'out.js'));
    expect(result.stderr).toBe('');
    expect(result.stdout.trim()).toBe('TypeError,TypeError,TypeError,TypeError,TypeError,2 1');
  } finally {
    await fixture.cleanup();
  }
});
