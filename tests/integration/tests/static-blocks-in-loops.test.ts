import { afterEach, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// 정적 블록의 `var` 는 그 블록의 것이다. 반복마다 새 변수가 필요해 반복문의 본문이 함수가 되어도 반복문 밖으로 나가지 않는다.
const block = `class C { static { var z = p, { q } = { q: p + 'q' }; for (var i = 0; i < 2; i++); function inner() { return z; } reads.push(() => [z, q, i, inner()].join()); } }`;
const loops: Record<string, string> = {
  'for-of': `for (const p of [1, 2]) { reads.push(() => p); ${block} }`,
  'for-in': `for (const p in { a: 1, b: 2 }) { reads.push(() => p); ${block} }`,
  for: `for (let p = 0; p < 2; p++) { reads.push(() => p); ${block} }`,
  while: `let n = 0; while (n < 2) { const p = n++; reads.push(() => p); ${block} }`,
  'do-while': `let n = 0; do { const p = n++; reads.push(() => p); ${block} } while (n < 2);`,
  'class expression': `for (const p of [1, 2]) { reads.push(() => p, () => K.name); var K = class { static { var z = p; reads.push(() => z); } }; }`,
  'same name outside': `var z = 'out'; for (const p of [1, 2]) { ${block} z += p; } reads.push(() => z);`,
  nested: `for (const o of [1, 2]) { for (const p of [o, 3]) { reads.push(() => p + o); ${block} } }`,
  await: `await (async () => { for (const p of [1, 2]) { reads.push(() => p); await 1; ${block} } })();`,
  yield: `for (const s of (function* () { for (const p of [1, 2]) { reads.push(() => p); yield; ${block} } })());`,
};
const source = `const run = async () => {
${Object.entries(loops)
  .map(
    ([name, loop]) =>
      `{ const reads = []; ${loop} console.log(${JSON.stringify(name)}, reads.map((read) => read()).join(' ')); }`,
  )
  .join('\n')}
};
run();`;

describe('static blocks in loops', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  test.each([
    ['es5', []],
    ['es5', ['--minify']],
    ['es2015', []],
    ['react-native', []],
    ['react-native', ['--minify']],
  ])('%s %p', async (target, args) => {
    const fixture = await createFixture({ 'entry.js': source });
    cleanup = fixture.cleanup;
    const entry = join(fixture.dir, 'entry.js');
    const out = join(fixture.dir, 'out.cjs');
    const kind = target === 'react-native' ? '--platform=react-native' : `--target=${target}`;
    const built = await runZntc(['--bundle', entry, kind, '--format=iife', '-o', out, ...args]);
    expect(built.exitCode, built.stderr).toBe(0);
    const ran = await runNode(out);
    expect(ran.stdout, ran.stderr).toBe((await runNode(entry)).stdout);
  });
});
