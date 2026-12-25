import { describe, test, expect } from 'bun:test';
import {
  createFixture,
  createNdjsonTail,
  killAndWait,
  runNode,
  runZntc,
  spawnWatchJson,
  waitForNdjsonLines,
  ZNTC_BIN,
} from './helpers';
import { join } from 'node:path';
import {
  existsSync,
  mkdirSync,
  readFileSync,
  realpathSync,
  rmdirSync,
  unlinkSync,
  writeFileSync,
} from 'node:fs';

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

test('--watch reports the errors of a rebuild, with and without output', async () => {
  const { dir, cleanup } = await createFixture({ 'entry.ts': 'console.log(1);' });
  const entry = join(dir, 'entry.ts');
  const proc = Bun.spawn([ZNTC_BIN, 'bundle', entry, '--watch', '-o', join(dir, 'out.js')], {
    stdout: 'ignore',
    stderr: 'pipe',
  });
  let stderr = '';
  const reading = (async () => {
    for await (const chunk of proc.stderr) stderr += new TextDecoder().decode(chunk);
  })();
  const waitForLog = async (text: string) => {
    const deadline = Date.now() + 10000;
    while (!stderr.includes(text) && Date.now() < deadline) await Bun.sleep(20);
    expect(stderr).toContain(text);
  };
  try {
    await waitForLog('Watching');
    await Bun.sleep(60);
    writeFileSync(entry, 'const ok = 1;\n  const = 2;\n');
    await waitForLog('entry.ts:2:9: Binding pattern expected');
    await waitForLog('Rebuild failed');
    await Bun.sleep(60);
    // Written out, but the import fails where it runs.
    writeFileSync(entry, 'import "./ghost";\nconsole.log(2);\n');
    await waitForLog('entry.ts:1:8: Cannot resolve module');
    await waitForLog('hint: ./ghost');
    expect(readFileSync(join(dir, 'out.js'), 'utf8')).toContain('console.log(2)');
  } finally {
    proc.kill();
    await reading;
    await cleanup();
  }
}, 30000);

describe('--watch-json', () => {
  test('does not create a missing watch config as its own output', async () => {
    const { dir, cleanup } = await createFixture({ 'entry.js': 'console.log(42);' });
    try {
      for (const name of ['tsconfig.json', 'zntc.config.json']) {
        const events = join(dir, name + '.ndjson');
        const proc = spawnWatchJson(
          ['--bundle', 'entry.js', '--watch-json', '-o', name],
          events,
          dir,
        );
        try {
          const [ready] = await waitForNdjsonLines(events, 1, createNdjsonTail());
          expect(ready).toMatchObject({ type: 'ready', success: false, bytes: 0 });
          expect(ready.error).toContain('overwrite input file');
          expect(existsSync(join(dir, name))).toBe(false);
        } finally {
          await killAndWait(proc);
        }
      }
    } finally {
      await cleanup();
    }
  });

  test('reloads zntc.config.json without repeating ready or cleaning the output directory', async () => {
    const { dir, cleanup } = await createFixture({ 'entry.js': 'console.log(42);' });
    const config = join(dir, 'zntc.config.json');
    const output = join(dir, 'dist', 'bundle.js');
    const keep = join(dir, 'dist', 'keep.txt');
    const events = join(dir, 'events.ndjson');
    const proc = spawnWatchJson(
      [
        '--bundle',
        'entry.js',
        '--watch-json',
        '--clean',
        '--outdir',
        'dist',
        '--footer:js=/*cli*/',
      ],
      events,
      dir,
    );
    const tail = createNdjsonTail();
    try {
      expect((await waitForNdjsonLines(events, 1, tail))[0].type).toBe('ready');
      writeFileSync(keep, 'preserve');
      for (const [index, banner] of ['first', 'second', null, 'third'].entries()) {
        if (banner === null) unlinkSync(config);
        else
          writeFileSync(
            config,
            JSON.stringify({ banner: '/*config-' + banner + '*/', footer: '/*file*/' }),
          );
        const lines = await waitForNdjsonLines(events, index + 2, tail);
        expect(lines[index + 1]).toMatchObject({
          type: 'rebuild',
          success: true,
          graph_changed: true,
        });
        const contents = readFileSync(output, 'utf8');
        if (banner === null) expect(contents).not.toContain('/*config-');
        else expect(contents).toContain('/*config-' + banner + '*/');
        expect(contents).toContain('/*cli*/');
        expect(contents).not.toContain('/*file*/');
        expect(readFileSync(keep, 'utf8')).toBe('preserve');
      }
    } finally {
      await killAndWait(proc);
      await cleanup();
    }
  }, 30000);

  test('wrapped JS uses the published worker URL on initial build and after a worker-only edit', async () => {
    const { dir, cleanup } = await createFixture({
      'package.json': '{"type":"module"}',
      'entry.js': `
        function launch() { new Worker(new URL("./worker.js", import.meta.url), { type: "module" }); }
        launch();
        new Worker(new URL("./worker.js", import.meta.url), { type: "module" });
        console.log(new URL("./worker.js", "https://cdn.example/").href);
      `,
      'launch.mjs': `
        import { Worker } from "node:worker_threads";
        globalThis.Worker = Worker;
        await import("./dist/bundle.js");
      `,
      'worker.js': 'import { value } from "./nested.js"; console.log(value);',
      'nested.js': 'export const value = "INITIAL";',
    });
    const output = join(dir, 'dist', 'bundle.js');
    const dep = join(dir, 'nested.js');
    const events = join(dir, 'events.ndjson');
    const proc = spawnWatchJson(
      [
        '--bundle',
        join(dir, 'entry.js'),
        '--watch-json',
        '--dev',
        '--format=esm',
        '--platform=browser',
        '-o',
        output,
      ],
      events,
    );
    const tail = createNdjsonTail();
    const execute = async (token: string) => {
      const { stdout } = await runNode(join(dir, 'launch.mjs'));
      expect(stdout.split('\n').sort()).toEqual(
        [token, token, 'https://cdn.example/worker.js'].sort(),
      );
    };
    try {
      const [ready] = await waitForNdjsonLines(events, 1, tail);
      expect(ready.type).toBe('ready');
      await execute('INITIAL');
      writeFileSync(dep, 'export const value = "UPDATED";');
      const [, rebuilt] = await waitForNdjsonLines(events, 2, tail);
      expect(rebuilt).toMatchObject({ success: true, graph_changed: true });
      expect(rebuilt.changed).toContain(realpathSync(dep));
      await execute('UPDATED');
    } finally {
      await killAndWait(proc);
      await cleanup();
    }
  }, 30000);

  for (const layout of ['--splitting', '--preserve-modules', '--outdir']) {
    test(
      'tsconfig reload updates outDir and source map roots with ' + layout,
      async () => {
        const config = (outDir?: string, sourceMap = true) =>
          JSON.stringify({
            compilerOptions: {
              outDir,
              sourceMap,
              jsxFactory: sourceMap ? 'newFactory' : 'oldFactory',
            },
          });
        const { dir, cleanup } = await createFixture({
          'entry.tsx': 'console.log(<section />);',
          'tsconfig.json': config('first', false),
          'second/keep.txt': 'not authorized for cleanup',
        });
        const explicit = layout === '--outdir';
        const file = explicit ? 'explicit/bundle.js' : 'second/entry.js';
        const log = join(dir, 'events.ndjson');
        const proc = spawnWatchJson(
          [
            '--bundle',
            'entry.tsx',
            '--format=esm',
            layout,
            ...(explicit ? ['explicit'] : []),
            '--watch-json',
          ],
          log,
          dir,
        );
        const tail = createNdjsonTail();
        const event = async (n: number) => (await waitForNdjsonLines(log, n + 1, tail))[n];
        try {
          expect((await event(0)).type).toBe('ready');
          const first = join(dir, explicit ? file : 'first/entry.js');
          expect(readFileSync(first, 'utf8')).toContain('oldFactory');
          writeFileSync(join(dir, 'tsconfig.json'), config('second'));
          expect((await event(1)).success).toBe(true);
          expect(readFileSync(join(dir, file), 'utf8')).toContain('newFactory');
          expect(JSON.parse(readFileSync(join(dir, file + '.map'), 'utf8')).sources).toContain(
            'entry.tsx',
          );
          expect(readFileSync(join(dir, 'second/keep.txt'), 'utf8')).toBe(
            'not authorized for cleanup',
          );
          if (!explicit) {
            expect(readFileSync(first, 'utf8')).toContain('oldFactory');
            writeFileSync(join(dir, 'tsconfig.json'), config());
            expect(await event(2)).toMatchObject({
              success: false,
              error: expect.stringContaining('--outdir'),
            });
            expect(existsSync(join(dir, 'entry.js'))).toBe(false);
            writeFileSync(join(dir, 'tsconfig.json'), config('third', false));
            expect((await event(3)).success).toBe(true);
            expect(readFileSync(join(dir, 'third/entry.js'), 'utf8')).toContain('oldFactory');
            expect(existsSync(join(dir, 'third/entry.js.map'))).toBe(false);
          }
        } finally {
          await killAndWait(proc);
          await cleanup();
        }
      },
      25000,
    );
  }

  test('tsconfig watch reloads inherited paths and observes the replacement module', async () => {
    const config = (file: string) =>
      JSON.stringify({ compilerOptions: { paths: { alias: [file] } } });
    const { dir, cleanup } = await createFixture({
      'entry.ts': 'import "alias";',
      'tsconfig.json': '{"extends":"./base.json"}',
      'base.json': config('./a.ts'),
      'a.ts': 'console.log("ALIAS_BEFORE");',
      'b.ts': 'console.log("ALIAS_AFTER");',
    });
    const output = join(dir, 'bundle.js');
    const log = join(dir, 'watch.ndjson');
    const proc = spawnWatchJson(
      ['--bundle', join(dir, 'entry.ts'), '--watch-json', '-o', output],
      log,
    );
    const tail = createNdjsonTail();
    const read = async (index: number) => (await waitForNdjsonLines(log, index + 1, tail))[index];
    try {
      await read(0);
      expect(readFileSync(output, 'utf8')).toContain('ALIAS_BEFORE');
      writeFileSync(join(dir, 'base.json'), config('./b.ts'));
      expect((await read(1)).success).toBe(true);
      expect(readFileSync(output, 'utf8')).toContain('ALIAS_AFTER');
      writeFileSync(join(dir, 'b.ts'), 'console.log("ALIAS_UPDATED");');
      expect((await read(2)).success).toBe(true);
      expect(readFileSync(output, 'utf8')).toContain('ALIAS_UPDATED');
    } finally {
      await killAndWait(proc);
      await cleanup();
    }
  }, 25000);

  test('polyfill-only edits and restoration after deletion republish the full bundle', async () => {
    const { dir, cleanup } = await createFixture({
      'entry.js': 'console.log("ENTRY");',
      'bundle.js': 'LAST_GOOD',
    });
    const polyfill = join(dir, 'prelude.js');
    const output = join(dir, 'bundle.js');
    const events = join(dir, 'events.ndjson');
    const proc = spawnWatchJson(
      [
        '--bundle',
        join(dir, 'entry.js'),
        '--polyfill=' + polyfill,
        '--watch-json',
        '--dev',
        '--log-level=silent',
        '-o',
        output,
      ],
      events,
    );
    const tail = createNdjsonTail();
    const read = async (index: number) =>
      (await waitForNdjsonLines(events, index + 1, tail))[index];
    try {
      const ready = await read(0);
      expect(ready).toMatchObject({ type: 'ready', success: false, bytes: 0 });
      expect(ready.error).toContain('polyfill');
      expect(readFileSync(output, 'utf8')).toBe('LAST_GOOD');
      for (const [index, token] of ['CREATED', 'EDITED'].entries()) {
        writeFileSync(polyfill, `globalThis.token = "${token}";`);
        expect(await read(index + 1)).toMatchObject({ success: true, graph_changed: true });
        expect(readFileSync(output, 'utf8')).toContain(token);
      }
      const lastGood = readFileSync(output, 'utf8');
      unlinkSync(polyfill);
      expect((await read(3)).success).toBe(false);
      expect(readFileSync(output, 'utf8')).toBe(lastGood);
      writeFileSync(polyfill, 'globalThis.token = "RESTORED";');
      expect(await read(4)).toMatchObject({ success: true, graph_changed: true });
      expect(readFileSync(output, 'utf8')).toContain('RESTORED');
    } finally {
      await killAndWait(proc);
      await cleanup();
    }
  }, 30000);

  for (const dev of [false, true]) {
    test(`blocking diagnostics preserve the last published files and recover (dev=${dev})`, async () => {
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
        expect(ready.error).toContain('entry.js:1:10: No matching export "value"');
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
        expect(failed.error).toContain('entry.js:1:10: No matching export "value"');
        expect(readOutputs()).toEqual(good);
        const recovered = await rebuild(3, 'export const value = "RECOVERED";');
        expect(recovered.success).toBe(true);
        expect(readOutputs()[0]).toContain('RECOVERED');
        if (dev) {
          // The failure replaced nothing, so the repair updates what runs since `first`.
          expect(recovered.graph_changed).toBeUndefined();
          expect(recovered.updates).toEqual([
            expect.objectContaining({
              id: expect.stringMatching(/dep\.js$/),
              code: expect.stringContaining('RECOVERED'),
            }),
          ]);
          const next = await rebuild(4, 'export const value = "NEXT";');
          expect(next.graph_changed).toBeUndefined();
          expect(next.updates).toBeArray();
        }
      } finally {
        await killAndWait(proc);
        await cleanup();
      }
    }, 30000);
  }

  test('unresolved imports still publish external references', async () => {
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
  }, 30000);

  for (const splitting of [false, true]) {
    test(`rebuild publishes new CSS and recovers from a failed asset write (splitting=${splitting})`, async () => {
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
    }, 30000);
  }

  test('initial build emits ready event with files and bytes', async () => {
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
  }, 30000);

  test('stdout contains only valid NDJSON, no human-readable messages', async () => {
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
  }, 30000);

  test('rebuild event emitted on file change', async () => {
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
  }, 30000);

  test('no raw bundle content on stdout without -o flag', async () => {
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
  }, 30000);

  test('code splitting with --outdir emits ready event', async () => {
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
  }, 30000);

  for (const spec of ['logo.png', './logo.png']) {
    test(`missing CSS URL ${spec} is watched through creation, removal and recovery`, async () => {
      const { dir, cleanup } = await createFixture({
        'entry.js': 'import "./style.css";',
        'style.css': `.bg { background: url(${spec}); }`,
      });
      const log = join(dir, 'watch.ndjson');
      const asset = join(realpathSync(dir), 'logo.png');
      const css = join(dir, 'entry.css');
      const proc = spawnWatchJson(
        ['--watch-json', '--bundle', join(dir, 'entry.js'), '-o', join(dir, 'out.js')],
        log,
      );
      const tail = createNdjsonTail();
      try {
        await waitForNdjsonLines(log, 1, tail);
        expect(readFileSync(css, 'utf8')).toContain(spec);
        for (const [i, bytes] of ['a', null, 'b'].entries()) {
          if (bytes) writeFileSync(asset, bytes.repeat(5000));
          else unlinkSync(asset);
          const event = (await waitForNdjsonLines(log, i + 2, tail, { timeoutMs: 5000 }))[i + 1];
          expect(event.success).toBe(true);
          expect(event.changed).toContain(asset);
          const text = readFileSync(css, 'utf8');
          if (bytes) {
            const match = text.match(/logo-[a-zA-Z0-9_-]+\.png/);
            expect(match).not.toBeNull();
            expect(readFileSync(join(dir, match![0]), 'utf8')).toBe(bytes.repeat(5000));
          } else {
            expect(text).toContain(spec);
          }
        }
      } finally {
        await killAndWait(proc);
        await cleanup();
      }
    }, 25000);
  }

  test('missing relative watch folder observes its first populated tree and edits', async () => {
    const { dir, cleanup } = await createFixture({ 'entry.js': 'console.log("ENTRY");' });
    const log = join(dir, 'events.ndjson');
    const proc = spawnWatchJson(
      ['--bundle', 'entry.js', '-o', 'out.js', '--watch-json', '--watch-folder=future/data'],
      log,
      dir,
    );
    const tail = createNdjsonTail();
    try {
      await waitForNdjsonLines(log, 1, tail);
      const path = join(realpathSync(dir), 'future/data/nested/file.txt');
      mkdirSync(join(dir, 'future/data/nested'), { recursive: true });
      for (const [i, value] of ['initial', 'changed'].entries()) {
        writeFileSync(path, value);
        expect((await waitForNdjsonLines(log, i + 2, tail))[i + 1]).toMatchObject({
          type: 'rebuild',
          success: true,
          changed: [path],
        });
      }
    } finally {
      await killAndWait(proc);
      await cleanup();
    }
  }, 20000);

  test('watch folder discovers new nested files after startup without re-emitting ignored paths', async () => {
    const { dir, cleanup } = await createFixture({
      'entry.js': 'console.log("MAIN");',
      'data/old.json': '{}',
    });
    const root = join(realpathSync(dir), 'data');
    const log = join(dir, 'watch.ndjson');
    const proc = spawnWatchJson(
      [
        '--bundle',
        join(dir, 'entry.js'),
        '-o',
        join(root, 'bundle.json'),
        '--watch-json',
        `--watch-folder=${root}`,
        '--watch-include=**/*.json',
        '--watch-exclude=**/ignored.json',
      ],
      log,
    );
    const tail = createNdjsonTail();
    try {
      await waitForNdjsonLines(log, 1, tail);
      const nested = join(root, 'nested');
      mkdirSync(nested);
      writeFileSync(join(nested, 'ignored.json'), '{}');
      writeFileSync(join(nested, 'unrelated.txt'), 'ignored');
      const path = join(nested, 'added.json');
      for (const [i, contents] of ['one', null, 'one'].entries()) {
        if (contents) writeFileSync(path, contents);
        else unlinkSync(path);
        const event = (await waitForNdjsonLines(log, i + 2, tail, { timeoutMs: 5000 }))[i + 1];
        expect(event).toMatchObject({ type: 'rebuild', success: true, changed: [path] });
      }
      await Bun.sleep(350);
      expect(readFileSync(log, 'utf8').trim().split('\n')).toHaveLength(4);
    } finally {
      await killAndWait(proc);
      await cleanup();
    }
  }, 25000);

  test('--watch-folder: 그래프 밖 파일 변경도 rebuild 트리거', async () => {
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

      // Rebuilding the graph must retain the independently configured folder.
      for (const k of [2, 3, 4]) {
        await new Promise((r) => setTimeout(r, 100));
        writeFileSync(join(assetsDir, 'config.json'), JSON.stringify({ k }));
        const events = await waitForNdjsonLines(jsonOut, k, tail, { timeoutMs: 5000 });
        expect(events[k - 1]).toMatchObject({ type: 'rebuild', success: true });
      }
    } finally {
      await killAndWait(proc);
      await cleanup();
    }
  }, 30000);
});
