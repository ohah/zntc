import { afterEach, describe, expect, test } from 'bun:test';
import { mkdirSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runZntc } from './helpers';

// #4603: worker chunks were always emitted as classic IIFE scripts, which
// cannot express `import`. An external import in a worker vanished without a
// diagnostic and left a dangling reference (ReferenceError at runtime), even
// for `new Worker(url, { type: 'module' })`. A worker that every reference
// creates as a module worker is now emitted as ESM and keeps the import; a
// classic worker without a global mapping cannot emit the dependency.
// In that case the worker build fails and the previous parent must survive.
const worker =
  "import { thing } from 'some-external-pkg';\nself.onmessage = () => { console.log(thing); };\n";

describe('module workers keep external imports (#4603)', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  const build = async (main: string, format: string) => {
    const created = await createFixture({ 'src/main.ts': main, 'src/w.ts': worker });
    cleanup = created.cleanup;
    const outDir = join(created.dir, 'dist');
    mkdirSync(outDir);
    writeFileSync(join(outDir, 'out.js'), 'previous build');
    const result = await runZntc([
      '--bundle',
      join(created.dir, 'src/main.ts'),
      '-o',
      join(outDir, 'out.js'),
      `--format=${format}`,
      '--external',
      'some-external-pkg',
    ]);
    const workerFiles = readdirSync(outDir).filter((f) => f.startsWith('w-'));
    return {
      result,
      parent: readFileSync(join(outDir, 'out.js'), 'utf8'),
      chunks: workerFiles.map((name) => readFileSync(join(outDir, name), 'utf8')),
    };
  };

  for (const format of ['esm', 'iife']) {
    test(`module worker is emitted as ESM (${format} parent)`, async () => {
      const { result, chunks, parent } = await build(
        "const w = new Worker(new URL('./w.ts', import.meta.url), { type: 'module' });\nconsole.log(w);\n",
        format,
      );
      expect(result.exitCode, result.stderr).toBe(0);
      expect(chunks).toHaveLength(1);
      expect(parent).not.toBe('previous build');
      expect(chunks[0]).toContain('import { thing } from "some-external-pkg"');
      expect(chunks[0]).not.toContain('(() => {');
    });
  }

  for (const mixed of [false, true]) {
    test(`a classic worker missing a global blocks parent output (mixed=${mixed})`, async () => {
      const classic = "new Worker(new URL('./w.ts', import.meta.url));";
      const module = "new Worker(new URL('./w.ts', import.meta.url), { type: 'module' });";
      const { result, chunks, parent } = await build(mixed ? module + classic : classic, 'esm');
      expect(result.exitCode).toBe(1);
      expect(result.stderr).toContain('some-external-pkg');
      expect(result.stderr.match(/cannot be emitted in IIFE format/g)).toHaveLength(1);
      expect(chunks).toEqual([]);
      expect(parent).toBe('previous build');
    });
  }
});
