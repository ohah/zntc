import { describe, test, expect } from 'bun:test';
import {
  createFixture,
  createNdjsonTail,
  killAndWait,
  runZntc,
  spawnWatchJson,
  waitForNdjsonLines,
} from './helpers';
import { join } from 'node:path';
import { existsSync, mkdirSync, readFileSync, rmdirSync, unlinkSync, writeFileSync } from 'node:fs';

/**
 * --watch-json 통합 테스트
 *
 * --watch-json은 --watch + NDJSON stdout 출력 모드.
 * stdout에는 NDJSON 이벤트만 출력되어야 하며,
 * 인간용 상태 메시지나 raw 번들 내용이 섞이면 안 됨.
 */

test('bundle -o rejects a trailing separator before creating or overwriting a file', async () => {
  const { dir, cleanup } = await createFixture({
    'entry.js': 'console.log("NEW");',
    'existing.js': 'ORIGINAL',
  });
  try {
    for (const name of ['existing.js', 'missing.js']) {
      const output = join(dir, name);
      const result = await runZntc(['--bundle', join(dir, 'entry.js'), '-o', output + '/']);
      expect(result.exitCode).not.toBe(0);
      expect(result.stderr).toContain('expected a file path');
    }
    expect(readFileSync(join(dir, 'existing.js'), 'utf8')).toBe('ORIGINAL');
    expect(existsSync(join(dir, 'missing.js'))).toBe(false);
  } finally {
    await cleanup();
  }
});

test('split entry names cannot escape the requested output directory', async () => {
  const { dir, cleanup } = await createFixture({ 'entry.js': 'console.log(42);' });
  try {
    const result = await runZntc([
      '--bundle',
      join(dir, 'entry.js'),
      '--format=esm',
      '--splitting',
      '--outdir',
      join(dir, 'dist'),
      '--entry-names=../outside/[name]',
    ]);
    expect(result.exitCode).not.toBe(0);
    expect(existsSync(join(dir, 'outside'))).toBe(false);
  } finally {
    await cleanup();
  }
});

describe('--watch-json', () => {
  for (const dev of [false, true]) {
    test(
      `blocking diagnostics preserve the last published files and recover (dev=${dev})`,
      { timeout: 30000 },
      async () => {
        const invalid = 'export const other = "NOT_EXPORTED";';
        const { dir, cleanup } = await createFixture({
          'entry.js': 'import { value } from "./dep.js"; console.log(value);',
          'dep.js': invalid,
          'out.js': 'PREVIOUS',
          'out.js.map': 'PREVIOUS_MAP',
          'meta.json': 'PREVIOUS_META',
        });
        const js = join(dir, 'out.js');
        const meta = join(dir, 'meta.json');
        const readOutputs = () => [js, js + '.map', meta].map((path) => readFileSync(path, 'utf8'));
        const previous = readOutputs();
        const events = join(dir, 'events.ndjson');
        const proc = spawnWatchJson(
          [
            '--bundle',
            join(dir, 'entry.js'),
            '--watch-json',
            '--format=esm',
            '--sourcemap',
            '--metafile=' + meta,
            ...(dev ? ['--dev'] : []),
            '-o',
            js,
          ],
          events,
        );
        const tail = createNdjsonTail();
        try {
          const [ready] = await waitForNdjsonLines(events, 1, tail);
          expect(ready).toMatchObject({ type: 'ready', bytes: 0, success: false });
          expect(ready.error).toContain('No matching export "value"');
          expect(readOutputs()).toEqual(previous);
          const rebuild = async (index: number, source: string) => {
            await Bun.sleep(60);
            writeFileSync(join(dir, 'dep.js'), source);
            return (await waitForNdjsonLines(events, index + 1, tail))[index];
          };
          const first = await rebuild(1, 'export const value = "FIRST";');
          expect(first.success).toBe(true);
          if (dev) expect(first.graph_changed).toBe(true);
          const good = readOutputs();
          expect(good[0]).toContain('FIRST');
          expect(JSON.parse(good[1]).version).toBe(3);
          expect(JSON.parse(good[2]).inputs).toBeDefined();
          const failed = await rebuild(2, invalid);
          expect(failed).toMatchObject({ type: 'rebuild', success: false });
          expect(failed.error).toContain('No matching export "value"');
          expect(readOutputs()).toEqual(good);
          const recovered = await rebuild(3, 'export const value = "RECOVERED";');
          expect(recovered.success).toBe(true);
          expect(readOutputs()[0]).toContain('RECOVERED');
          if (dev) {
            expect(recovered.graph_changed).toBe(true);
            expect(recovered.updates).toBeUndefined();
            const next = await rebuild(4, 'export const value = "NEXT";');
            expect(next.graph_changed).toBeUndefined();
            expect(next.updates).toBeArray();
          }
        } finally {
          await killAndWait(proc);
          await cleanup();
        }
      },
    );
  }

  test('unresolved imports still publish external references', { timeout: 30000 }, async () => {
    const { dir, cleanup } = await createFixture({
      'entry.js': 'import { value } from "missing-watch-pkg"; console.log(value);',
    });
    const js = join(dir, 'out.js');
    const events = join(dir, 'events.ndjson');
    const proc = spawnWatchJson(
      ['--bundle', join(dir, 'entry.js'), '--format=esm', '--watch-json', '-o', js],
      events,
    );
    try {
      const tail = createNdjsonTail();
      const [ready] = await waitForNdjsonLines(events, 1, tail);
      expect(ready.error).toBeUndefined();
      expect(readFileSync(js, 'utf8')).toContain('missing-watch-pkg');
      await Bun.sleep(60);
      writeFileSync(join(dir, 'entry.js'), 'import "another-missing-watch-pkg";');
      const [, rebuild] = await waitForNdjsonLines(events, 2, tail);
      expect(rebuild.success).toBe(true);
      expect(readFileSync(js, 'utf8')).toContain('another-missing-watch-pkg');
    } finally {
      await killAndWait(proc);
      await cleanup();
    }
  });

  for (const splitting of [false, true]) {
    test(
      `rebuild publishes new CSS and recovers from a failed asset write (splitting=${splitting})`,
      { timeout: 30000 },
      async () => {
        const { dir, cleanup } = await createFixture({
          'entry.ts': 'export const marker = "INITIAL";',
          'style.css': '.added { color: tomato; }',
        });
        const entry = join(dir, 'entry.ts');
        const dist = join(dir, 'dist');
        const js = join(dist, 'entry.js');
        const css = join(dist, 'entry.css');
        const eventsFile = join(dir, 'events.ndjson');
        const output = splitting ? ['--splitting', '--outdir', dist] : ['-o', js];
        const proc = spawnWatchJson(
          ['--bundle', entry, '--format=esm', '--watch-json', '--sourcemap', ...output],
          eventsFile,
        );
        const tail = createNdjsonTail();
        try {
          const ready = await waitForNdjsonLines(eventsFile, 1, tail);
          expect(ready[0].type).toBe('ready');
          const rebuild = async (index: number, value: string) => {
            await Bun.sleep(60);
            writeFileSync(entry, `import "./style.css"; export const marker = "${value}";`);
            return (await waitForNdjsonLines(eventsFile, index + 1, tail))[index];
          };
          expect((await rebuild(1, 'FIRST')).success).toBe(true);
          expect(readFileSync(css, 'utf8')).toContain('tomato');
          expect(readFileSync(js, 'utf8')).toContain('FIRST');
          unlinkSync(css);
          mkdirSync(css);
          const failed = await rebuild(2, 'FAILED');
          expect(failed.success).toBe(false);
          expect(failed.error).toMatch(/\S/);
          rmdirSync(css);
          expect((await rebuild(3, 'RECOVERED')).success).toBe(true);
          expect(readFileSync(css, 'utf8')).toContain('tomato');
          expect(readFileSync(js, 'utf8')).toContain('RECOVERED');
          expect(JSON.parse(readFileSync(js + '.map', 'utf8')).version).toBe(3);
        } finally {
          await killAndWait(proc);
          await cleanup();
        }
      },
    );
  }

  test('initial build emits ready event with files and bytes', { timeout: 30000 }, async () => {
    const { dir, cleanup } = await createFixture({
      'entry.ts': `export const hello = "world";`,
    });
    const outFile = join(dir, 'out.js');
    const jsonOut = join(dir, 'ndjson.txt');

    const proc = spawnWatchJson(
      ['--bundle', join(dir, 'entry.ts'), '-o', outFile, '--watch-json'],
      jsonOut,
    );
    const tail = createNdjsonTail();

    try {
      const events = await waitForNdjsonLines(jsonOut, 1, tail);
      const ready = events[0];

      expect(ready.type).toBe('ready');
      expect(typeof ready.files).toBe('number');
      expect(ready.files as number).toBeGreaterThan(0);
      expect(typeof ready.bytes).toBe('number');
      expect(ready.bytes as number).toBeGreaterThan(0);

      // 초기 빌드에서 번들 파일이 생성되어야 함
      const bundled = readFileSync(outFile, 'utf8');
      expect(bundled).toContain('hello');
    } finally {
      await killAndWait(proc);
      await cleanup();
    }
  });

  test(
    'stdout contains only valid NDJSON, no human-readable messages',
    { timeout: 30000 },
    async () => {
      const { dir, cleanup } = await createFixture({
        'entry.ts': `export const x = 42;`,
      });
      const outFile = join(dir, 'out.js');
      const jsonOut = join(dir, 'ndjson.txt');

      const proc = spawnWatchJson(
        ['--bundle', join(dir, 'entry.ts'), '-o', outFile, '--watch-json'],
        jsonOut,
      );
      const tail = createNdjsonTail();

      try {
        const events = await waitForNdjsonLines(jsonOut, 1, tail);
        const ready = events[0];

        // 첫 번째 stdout 라인이 valid JSON이어야 함
        expect(ready.type).toBe('ready');
        // "Bundled →" 같은 인간용 메시지가 없어야 함
        expect(JSON.stringify(ready)).not.toContain('Bundled');
      } finally {
        await killAndWait(proc);
        await cleanup();
      }
    },
  );

  test('rebuild event emitted on file change', { timeout: 30000 }, async () => {
    const { dir, cleanup } = await createFixture({
      'entry.ts': `export const v = "initial";`,
    });
    const outFile = join(dir, 'out.js');
    const jsonOut = join(dir, 'ndjson.txt');

    const proc = spawnWatchJson(
      ['--bundle', join(dir, 'entry.ts'), '-o', outFile, '--watch-json'],
      jsonOut,
    );
    const tail = createNdjsonTail();

    try {
      // 1) ready 이벤트 수신
      const readyEvents = await waitForNdjsonLines(jsonOut, 1, tail);
      expect(readyEvents[0].type).toBe('ready');

      // 2) 파일 변경 (watch 폴링 간격 500ms 이후 감지됨)
      await new Promise((r) => setTimeout(r, 1000));
      writeFileSync(join(dir, 'entry.ts'), `export const v = "changed";`);

      // 3) rebuild 이벤트 수신 (ready + rebuild = 2 lines)
      const events = await waitForNdjsonLines(jsonOut, 2, tail, { timeoutMs: 15000 });
      const rebuild = events[1];
      expect(rebuild.type).toBe('rebuild');
      expect(rebuild.success).toBe(true);
      expect(Array.isArray(rebuild.changed)).toBe(true);
      expect((rebuild.changed as string[]).length).toBeGreaterThan(0);
      expect(typeof rebuild.bytes).toBe('number');

      // 4) 출력 파일이 갱신되어야 함
      const updated = readFileSync(outFile, 'utf8');
      expect(updated).toContain('changed');
    } finally {
      await killAndWait(proc);
      await cleanup();
    }
  });

  test('no raw bundle content on stdout without -o flag', { timeout: 30000 }, async () => {
    const { dir, cleanup } = await createFixture({
      'entry.ts': `export const big = "${'x'.repeat(100)}";`,
    });
    const jsonOut = join(dir, 'ndjson.txt');

    const proc = spawnWatchJson(['--bundle', join(dir, 'entry.ts'), '--watch-json'], jsonOut);
    const tail = createNdjsonTail();

    try {
      const events = await waitForNdjsonLines(jsonOut, 1, tail);
      const ready = events[0];

      // stdout 첫 줄이 valid JSON이어야 하고, raw JS 코드가 아님
      expect(ready.type).toBe('ready');
      expect(typeof ready.bytes).toBe('number');

      // stdout 전체가 valid NDJSON인지 확인 (raw 번들이 섞이면 안 됨)
      const content = readFileSync(jsonOut, 'utf8').trim();
      for (const line of content.split('\n').filter(Boolean)) {
        expect(() => JSON.parse(line)).not.toThrow();
      }
    } finally {
      await killAndWait(proc);
      await cleanup();
    }
  });

  test('code splitting with --outdir emits ready event', { timeout: 30000 }, async () => {
    const { dir, cleanup } = await createFixture({
      'entry.ts': `import("./lazy").then(m => m.default());`,
      'lazy.ts': `export default () => console.log("lazy");`,
    });
    const outDir = join(dir, 'dist');
    const jsonOut = join(dir, 'ndjson.txt');

    const proc = spawnWatchJson(
      [
        '--bundle',
        join(dir, 'entry.ts'),
        '--splitting',
        '--outdir',
        outDir,
        '--format=esm',
        '--watch-json',
      ],
      jsonOut,
    );
    const tail = createNdjsonTail();

    try {
      const events = await waitForNdjsonLines(jsonOut, 1, tail);
      const ready = events[0];

      expect(ready.type).toBe('ready');
      expect(ready.files as number).toBeGreaterThan(0);
      expect(ready.bytes as number).toBeGreaterThan(0);
    } finally {
      await killAndWait(proc);
      await cleanup();
    }
  });

  test('--watch-folder: 그래프 밖 파일 변경도 rebuild 트리거', { timeout: 30000 }, async () => {
    const { dir, cleanup } = await createFixture({
      'entry.ts': `export const v = "initial";`,
      'assets/config.json': `{"k":1}`,
    });
    const outFile = join(dir, 'out.js');
    const jsonOut = join(dir, 'ndjson.txt');
    const assetsDir = join(dir, 'assets');

    const proc = spawnWatchJson(
      [
        '--bundle',
        join(dir, 'entry.ts'),
        '-o',
        outFile,
        '--watch-json',
        `--watch-folder=${assetsDir}`,
      ],
      jsonOut,
    );
    const tail = createNdjsonTail();

    try {
      const readyEvents = await waitForNdjsonLines(jsonOut, 1, tail);
      expect(readyEvents[0].type).toBe('ready');
      // entry 파일 1개만 그래프에 있지만 watch-folder로 config.json도 감시 대상에 추가됨
      expect((readyEvents[0].files as number) >= 2).toBe(true);

      // 그래프 밖 파일 변경
      await new Promise((r) => setTimeout(r, 1000));
      writeFileSync(join(assetsDir, 'config.json'), `{"k":2}`);

      const events = await waitForNdjsonLines(jsonOut, 2, tail, { timeoutMs: 15000 });
      const rebuild = events[1];
      expect(rebuild.type).toBe('rebuild');
      expect(rebuild.success).toBe(true);
    } finally {
      await killAndWait(proc);
      await cleanup();
    }
  });
});
