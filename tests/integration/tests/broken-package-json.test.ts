import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { chmodSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

import { createFixture, runNode, runZntc } from './helpers';

describe('a package.json that cannot be used', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  const bundle = async (entry: string) => {
    const out = join(fixture.dir, `${entry.replaceAll('/', '-')}.out.mjs`);
    const built = await runZntc([
      '--bundle',
      join(fixture.dir, entry),
      '--platform=node',
      '--format=esm',
      '-o',
      out,
    ]);
    return { ...built, out };
  };

  beforeAll(async () => {
    fixture = await createFixture({
      'package.json': '{ "name": "app" }',
      'imports-comma.js': `import { a } from 'comma'; console.log(a);`,
      'imports-cut.js': `import { a } from 'cut'; console.log(a);`,
      'imports-list.js': `import { a } from 'list'; console.log(a);`,
      'imports-locked.js': `import { a } from 'locked'; console.log(a);`,
      'scoped.js': `import { a } from '@scope/cut/sub'; console.log(a);`,
      'node_modules/@scope/cut/package.json': '{ "exports": { "./sub": "./lib.js" }',
      'node_modules/@scope/cut/lib.js': 'export const a = 1;',
      'node_modules/comma/package.json': '{\n  "name": "comma",\n  "main": "./lib.js",\n}\n',
      'node_modules/comma/lib.js': 'export const a = 1;',
      'node_modules/cut/package.json': '{\n  "main": "./lib.js"',
      'node_modules/cut/lib.js': 'export const a = 1;',
      'node_modules/list/package.json': '["./lib.js"]',
      'node_modules/list/lib.js': 'export const a = 1;',
      'node_modules/locked/package.json': '{ "main": "./lib.js" }',
      'node_modules/locked/lib.js': 'export const a = 1;',
      'stray/index.js': `import { b } from './b.js'; console.log(b);`,
      'stray/b.js': 'export const b = 2;',
      'stray/package.json': '{ "name": "stray" "type": "module" }',
      'fine/index.js': 'console.log(3);',
      'fine/unused/package.json': '{',
    });
  });
  afterAll(() => fixture.cleanup());

  test.each([
    ['comma', 'node_modules/comma/package.json:4:1', 'Not valid JSON'],
    ['cut', 'node_modules/cut/package.json:2:', 'Unexpected end of JSON'],
    ['list', 'node_modules/list/package.json:1:1', 'Expected a JSON object'],
  ])(
    'is named with its position when an import of the package fails: %s',
    async (name, place, why) => {
      const built = await bundle(`imports-${name}.js`);
      expect(built.exitCode).not.toBe(0);
      expect(built.stderr).toContain(place);
      expect(built.stderr).toContain(why);
      expect(built.stderr).toContain(`imports-${name}.js`);
    },
  );

  test('is an error for a path inside of a scoped package', async () => {
    const built = await bundle('scoped.js');
    expect(built.exitCode).not.toBe(0);
    expect(built.stderr).toMatch(/error[^\n]*Unexpected end of JSON/i);
  });

  // Root may read every file.
  test.skipIf(process.platform === 'win32' || process.getuid?.() === 0)(
    'is named when it may not be read',
    async () => {
      const manifest = join(fixture.dir, 'node_modules/locked/package.json');
      chmodSync(manifest, 0);
      const built = await bundle('imports-locked.js');
      chmodSync(manifest, 0o644);
      expect(built.exitCode).not.toBe(0);
      expect(built.stderr).toContain('node_modules/locked/package.json');
      expect(built.stderr).toContain('No permission to read this file');
    },
  );

  test('gives a warning when every import works without it', async () => {
    const built = await bundle('stray/index.js');
    expect(built.exitCode, built.stderr).toBe(0);
    expect(built.stderr).toContain('stray/package.json:1:');
    expect((await runNode(built.out)).stdout).toBe('2');
  });

  test('says nothing about a file that no import looks at', async () => {
    const built = await bundle('fine/index.js');
    expect(built.exitCode, built.stderr).toBe(0);
    expect(built.stderr).not.toContain('package.json');
  });

  test('says nothing about the modules that ZNTC adds itself', async () => {
    const entry = join(fixture.dir, 'fine/helpers.js');
    writeFileSync(entry, 'class A { b = 1; }\nconsole.log({ ...new A() }.b);');
    const out = join(fixture.dir, 'helpers.out.js');
    const built = await runZntc(['--bundle', entry, '--target=es5', '-o', out]);
    expect(built.exitCode, built.stderr).toBe(0);
    expect(built.stderr).toBe('');
    expect((await runNode(out)).stdout).toBe('1');
  });

  test('is forgotten once it is repaired', async () => {
    writeFileSync(join(fixture.dir, 'stray/package.json'), '{ "name": "stray", "type": "module" }');
    const built = await bundle('stray/index.js');
    expect(built.exitCode, built.stderr).toBe(0);
    expect(built.stderr).not.toContain('package.json');
  });
});
