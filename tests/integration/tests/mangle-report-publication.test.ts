import { describe, expect, test } from 'bun:test';
import { mkdirSync, readFileSync, symlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import {
  createFixture,
  createNdjsonTail,
  killAndWait,
  runNode,
  runZntc,
  spawnWatchJson,
  waitForNdjsonLines,
} from './helpers';

const good = 'console.log("GOOD");';
const missing = 'import { absent } from "./dep.js"; console.log(absent);';
const fixture = {
  'entry.js': good,
  'dep.js': 'export const present = 1;',
  'report.json': 'OLD_REPORT',
  'out.js': 'OLD_BUNDLE',
  'out.js.map': 'OLD_MAP',
  'meta.json': 'OLD_META',
};

describe('mangle report publication', () => {
  test('worker entry and dependencies survive report path collisions', async () => {
    const worker = 'import { value } from "./dep.js"; console.log("worker", value);';
    const dependency = 'export const value = 42;';
    const { dir, cleanup } = await createFixture({
      'package.json': '{"type":"module"}',
      'main.js': 'new Worker(new URL("./src/worker.js", import.meta.url), { type: "module" });',
      'src/worker.js': worker,
      'src/dep.js': dependency,
      'launch.js': `
        import { Worker } from "node:worker_threads";
        globalThis.Worker = Worker;
        await import("./dist/main.js");
      `,
    });
    try {
      const targets = [join(dir, 'src/worker.js'), join(dir, 'src/dep.js')];
      if (process.platform !== 'win32') {
        symlinkSync(join(dir, 'src'), join(dir, 'alias'), 'dir');
        targets.push(join(dir, 'alias/worker.js'));
      }
      for (const path of targets) {
        const result = await runZntc([
          '--bundle',
          join(dir, 'main.js'),
          '--format=esm',
          '--minify',
          '--mangle-report=' + path,
          '-o',
          join(dir, 'dist/main.js'),
        ]);
        expect(result.exitCode, result.stderr).toBe(0);
        expect(result.stderr).toContain('OutputPathCollision');
        expect(readFileSync(join(dir, 'src/worker.js'), 'utf8')).toBe(worker);
        expect(readFileSync(join(dir, 'src/dep.js'), 'utf8')).toBe(dependency);
        expect((await runNode(join(dir, 'launch.js'))).stdout).toBe('worker 42');
      }
    } finally {
      await cleanup();
    }
  });

  test.skipIf(process.platform === 'win32')(
    'a symlink import protects its physical source',
    async () => {
      const { dir, cleanup } = await createFixture({
        ...fixture,
        'entry.js': 'import { present } from "./linked.js"; console.log(present);',
      });
      try {
        const source = join(dir, 'dep.js');
        symlinkSync(source, join(dir, 'linked.js'));
        const result = await runZntc([
          '--bundle',
          join(dir, 'entry.js'),
          '--preserve-symlinks',
          '--mangle-report=' + source,
          '-o',
          join(dir, 'out.js'),
        ]);
        expect(result.exitCode, result.stderr).toBe(0);
        expect(result.stderr).toContain('OutputPathCollision');
        expect(readFileSync(source, 'utf8')).toBe(fixture['dep.js']);
        expect((await runNode(join(dir, 'out.js'))).stdout).toBe('1');
      } finally {
        await cleanup();
      }
    },
  );

  test('a successful stdout bundle has a separate report with the emitted byte count', async () => {
    const { dir, cleanup } = await createFixture(fixture);
    try {
      const report = join(dir, 'report.json');
      const result = await runZntc([
        '--bundle',
        join(dir, 'entry.js'),
        '--mangle-report=' + report,
      ]);
      expect(result.exitCode, result.stderr).toBe(0);
      expect(result.stdout).toContain('GOOD');
      expect(JSON.parse(readFileSync(report, 'utf8')).bundle_size_bytes).toBe(
        Buffer.byteLength(result.stdout),
      );
    } finally {
      await cleanup();
    }
  });

  test('an explicitly configured signing input is never replaced by a report', async () => {
    const { dir, cleanup } = await createFixture({ ...fixture, 'key.txt': 'SENTINEL' });
    try {
      const key = join(dir, 'key.txt');
      const result = await runZntc([
        '--bundle',
        join(dir, 'entry.js'),
        '--mf-sign-key=' + key,
        '--mangle-report=' + key,
        '-o',
        join(dir, 'out.js'),
      ]);
      expect(result.exitCode, result.stderr).toBe(0);
      expect(result.stderr).toContain('OutputPathCollision');
      expect(readFileSync(key, 'utf8')).toBe('SENTINEL');
      expect(readFileSync(join(dir, 'out.js'), 'utf8')).toContain('GOOD');
    } finally {
      await cleanup();
    }
  });

  for (const [name, source] of [
    ['missing export', missing],
    ['missing worker', 'new Worker(new URL("./no-worker.js", import.meta.url));'],
    ['missing polyfill', good],
  ]) {
    test(`${name} preserves every output even with silent logging`, async () => {
      const { dir, cleanup } = await createFixture({ ...fixture, 'entry.js': source });
      try {
        const result = await runZntc([
          '--bundle',
          join(dir, 'entry.js'),
          '--format=esm',
          '--minify',
          '--log-level=silent',
          '--sourcemap',
          '--metafile=' + join(dir, 'meta.json'),
          '--mangle-report=' + join(dir, 'report.json'),
          ...(name === 'missing polyfill' ? ['--polyfill=' + join(dir, 'missing.js')] : []),
          '-o',
          join(dir, 'out.js'),
        ]);
        expect(result.exitCode).not.toBe(0);
        for (const path of ['out.js', 'out.js.map', 'meta.json', 'report.json'] as const) {
          expect(readFileSync(join(dir, path), 'utf8')).toBe(fixture[path]);
        }
      } finally {
        await cleanup();
      }
    });
  }

  test('unresolved external is emitted without replacing the successful report', async () => {
    const { dir, cleanup } = await createFixture({
      ...fixture,
      'entry.js': 'import "missing-unresolved-external";',
    });
    try {
      const result = await runZntc([
        '--bundle',
        join(dir, 'entry.js'),
        '--format=esm',
        '--mangle-report=' + join(dir, 'report.json'),
      ]);
      expect(result.exitCode).not.toBe(0);
      expect(result.stdout).toContain('missing-unresolved-external');
      expect(readFileSync(join(dir, 'report.json'), 'utf8')).toBe('OLD_REPORT');
    } finally {
      await cleanup();
    }
  });

  test('a required metafile write failure leaves the report untouched', async () => {
    const { dir, cleanup } = await createFixture(fixture);
    try {
      const result = await runZntc([
        '--bundle',
        join(dir, 'entry.js'),
        '--metafile=' + dir,
        '--mangle-report=' + join(dir, 'report.json'),
        '-o',
        join(dir, 'out.js'),
      ]);
      expect(result.exitCode).not.toBe(0);
      expect(readFileSync(join(dir, 'report.json'), 'utf8')).toBe('OLD_REPORT');
    } finally {
      await cleanup();
    }
  }, 30000);

  test('unwritable or conflicting report paths only warn and leave outputs intact', async () => {
    const { dir, cleanup } = await createFixture(fixture);
    try {
      const js = join(dir, 'out.js');
      const meta = join(dir, 'meta.json');
      const entry = join(dir, 'entry.js');
      mkdirSync(join(dir, 'nested'));
      for (const path of [dir, js, js + '.map', meta, entry, dir + '/nested/../out.js']) {
        const result = await runZntc([
          '--bundle',
          entry,
          '--sourcemap',
          '--metafile=' + meta,
          '--mangle-report=' + path,
          '-o',
          js,
        ]);
        expect(result.exitCode, result.stderr).toBe(0);
        expect(result.stderr).toContain('warning: --mangle-report');
        expect(readFileSync(entry, 'utf8')).toBe(good);
        expect(readFileSync(js, 'utf8')).toContain('GOOD');
        expect(JSON.parse(readFileSync(js + '.map', 'utf8')).version).toBe(3);
        expect(JSON.parse(readFileSync(meta, 'utf8')).inputs).toBeDefined();
      }
    } finally {
      await cleanup();
    }
  });

  test('watch refreshes the report only after successful publication', async () => {
    const { dir, cleanup } = await createFixture({ ...fixture, 'entry.js': missing });
    const entry = join(dir, 'entry.js');
    const js = join(dir, 'out.js');
    const report = join(dir, 'report.json');
    const events = join(dir, 'events.ndjson');
    const proc = spawnWatchJson(
      ['--bundle', entry, '--watch-json', '--minify', '--mangle-report=' + report, '-o', js],
      events,
    );
    const tail = createNdjsonTail();
    try {
      const [ready] = await waitForNdjsonLines(events, 1, tail);
      expect(ready.success).toBe(false);
      expect(readFileSync(report, 'utf8')).toBe('OLD_REPORT');
      const rebuild = async (index: number, source: string) => {
        await Bun.sleep(60);
        writeFileSync(entry, source);
        return (await waitForNdjsonLines(events, index + 1, tail))[index];
      };
      expect((await rebuild(1, good)).success).toBe(true);
      const first = readFileSync(report, 'utf8');
      expect(JSON.parse(first).bundle_size_bytes).toBe(readFileSync(js).length);
      expect((await rebuild(2, missing)).success).toBe(false);
      expect(readFileSync(report, 'utf8')).toBe(first);
      expect((await rebuild(3, 'console.log("RECOVERED LONGER");')).success).toBe(true);
      const recovered = readFileSync(report, 'utf8');
      expect(JSON.parse(recovered).bundle_size_bytes).toBe(readFileSync(js).length);
      expect(recovered).not.toBe(first);
    } finally {
      await killAndWait(proc);
      await cleanup();
    }
  }, 30000);
});
