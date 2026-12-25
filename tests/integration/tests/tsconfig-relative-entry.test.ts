import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

describe('a relative entry finds the tsconfig.json above it', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  beforeAll(async () => {
    fixture = await createFixture({
      'tsconfig.json':
        '{"compilerOptions":{"jsx":"react","jsxFactory":"h","paths":{"@/*":["./src/*"]}}}',
      'index.tsx': 'console.log(<a />);',
      'src/main.tsx': 'console.log(<a />);',
      'src/deep/page.tsx': 'console.log(<a />);',
      'src/value.ts': 'export const value = "through paths";',
      'src/bundled.tsx': 'import { value } from "@/value"; console.log(value, () => <a />);',
      'near/tsconfig.json': '{"compilerOptions":{"jsx":"react","jsxFactory":"near"}}',
      'near/main.tsx': 'console.log(<a />);',
    });
  });
  afterAll(() => fixture.cleanup());

  for (const bin of ['zig', 'js'] as const) {
    for (const [folder, entry, factory] of [
      ['.', 'index.tsx', 'h'],
      ['.', 'src/main.tsx', 'h'],
      ['.', './src/deep/page.tsx', 'h'],
      ['.', 'near/main.tsx', 'near'],
      ['src', 'main.tsx', 'h'],
      ['src/deep', '../main.tsx', 'h'],
      ['near', '../src/main.tsx', 'h'],
    ]) {
      test(`${bin}: ${entry} in ${folder}`, async () => {
        const out = await runZntcInDir(join(fixture.dir, folder), [entry], { bin });
        expect(out.exitCode, out.stderr).toBe(0);
        expect(out.stdout).toContain(`${factory}("a"`);
      });
    }

    test(`${bin}: bundle`, async () => {
      const args = ['--bundle', 'src/bundled.tsx', '--format=esm'];
      const out = await runZntcInDir(fixture.dir, args, { bin });
      expect(out.exitCode, out.stderr).toBe(0);
      expect(out.stdout).toContain('"through paths"');
      expect(out.stdout).toContain('h("a"');
    });
  }
});
