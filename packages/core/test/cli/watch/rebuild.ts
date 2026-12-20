import {
  describe,
  expect,
  join,
  mkdtempSync,
  mkdirSync,
  readFileSync,
  unlinkSync,
  readEvents,
  rmSync,
  spawnWatchJson,
  stopSpawnedProcess,
  test,
  tmpdir,
  waitForEvent,
  writeFileSync,
} from '../helpers';

describe('CLI: watch', () => {
  test('JS watch follows an external polyfill and filtered folder without publishing its own output twice', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-watch-outside-'));
    const app = join(dir, 'app');
    const data = join(dir, 'data');
    mkdirSync(app);
    mkdirSync(data);
    const entry = join(app, 'index.js');
    const polyfill = join(dir, 'startup.js');
    const outfile = join(app, 'build.js');
    const meta = join(app, 'meta.json');
    const log = join(dir, 'watch.log');
    const errors = join(dir, 'watch.err');
    writeFileSync(entry, 'console.log("APP");');
    writeFileSync(polyfill, 'console.log("ORIGINAL");');
    // Existing outputs are initially eligible for the explicit folder scan.
    writeFileSync(outfile, 'old');
    writeFileSync(meta, '{}');
    const proc = spawnWatchJson(
      [
        '--bundle',
        entry,
        '--outfile',
        outfile,
        '--sourcemap',
        '--metafile=' + meta,
        `--polyfill=${polyfill}`,
        `--watch-folder=${data}`,
        '--watch-folder=' + app,
        '--watch-include=*.js',
        '--watch-include=*.json',
        '--watch-include=*.map',
      ],
      app,
      log,
      errors,
    );
    const rebuilds = () => readEvents(log).filter((e) => e.type === 'rebuild');
    async function change(count: number, success: boolean) {
      for (let i = 0; i < 70 && rebuilds().length < count; i++)
        await new Promise((r) => setTimeout(r, 60));
      expect(rebuilds()).toHaveLength(count);
      expect(rebuilds().at(-1)?.success).toBe(success);
    }
    try {
      await waitForEvent(log, (e) => e.type === 'ready', 5000, errors);
      expect(readFileSync(outfile, 'utf8')).toContain('ORIGINAL');
      writeFileSync(join(data, 'ignored.txt'), 'ignore');
      await new Promise((r) => setTimeout(r, 300));
      await change(1, true);
      unlinkSync(polyfill);
      await change(2, false);
      expect(readFileSync(outfile, 'utf8')).toContain('ORIGINAL');
      writeFileSync(polyfill, 'console.log("RESTORED");');
      await change(3, true);
      expect(readFileSync(outfile, 'utf8')).toContain('RESTORED');
      expect(JSON.parse(readFileSync(outfile + '.map', 'utf8')).version).toBe(3);
      expect(JSON.parse(readFileSync(meta, 'utf8')).inputs).toBeDefined();
      writeFileSync(join(data, 'external.json'), '{}');
      await change(4, true);
      await new Promise((r) => setTimeout(r, 300));
      await change(4, true);
    } finally {
      await stopSpawnedProcess(proc);
      rmSync(dir, { recursive: true, force: true });
    }
  }, 20000);

  test('JS watch protects auxiliary inputs before writing the bundle or its metadata', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-watch-preflight-'));
    const entry = join(dir, 'index.js');
    const polyfill = join(dir, 'startup.js');
    const outfile = join(dir, 'out.js');
    const log = join(dir, 'watch.log');
    const errors = join(dir, 'watch.err');
    writeFileSync(entry, 'console.log("app");');
    writeFileSync(polyfill, 'console.log("protected");');
    writeFileSync(outfile, 'previous bundle');
    const proc = spawnWatchJson(
      ['--bundle', entry, '--outfile', outfile, '--polyfill=' + polyfill, '--metafile=' + polyfill],
      dir,
      log,
      errors,
    );
    try {
      await waitForEvent(log, (e) => e.type === 'ready', 5000, errors);
      expect(readEvents(log)[0]).toMatchObject({ type: 'rebuild', success: false });
      expect(readEvents(log)[0].error).toContain('overwrite input');
      expect(readFileSync(polyfill, 'utf8')).toBe('console.log("protected");');
      expect(readFileSync(outfile, 'utf8')).toBe('previous bundle');
    } finally {
      await stopSpawnedProcess(proc);
      rmSync(dir, { recursive: true, force: true });
    }
  }, 10000);

  test('JS watch JSON keeps bundle bytes off stdout without an output path', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-watch-stdout-'));
    const entry = join(dir, 'index.js');
    const log = join(dir, 'watch.log');
    const errors = join(dir, 'watch.err');
    writeFileSync(entry, 'console.log("BUNDLE_BYTES");');
    const proc = spawnWatchJson(['--bundle', entry], dir, log, errors);
    try {
      await waitForEvent(log, (e) => e.type === 'ready', 5000, errors);
      const events = readFileSync(log, 'utf8')
        .trim()
        .split('\n')
        .map((line) => JSON.parse(line));
      expect(events).toEqual([
        expect.objectContaining({ type: 'rebuild', success: true }),
        { type: 'ready' },
      ]);
    } finally {
      await stopSpawnedProcess(proc);
      rmSync(dir, { recursive: true, force: true });
    }
  }, 10000);

  test('--watch-json: 일반 entry 파일 변경은 rebuild (restart 아님)', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-watch-rebuild-not-restart-'));
    writeFileSync(join(dir, 'index.ts'), 'export const x = 1;');
    writeFileSync(join(dir, 'zntc.config.json'), `{}`);
    const outDir = join(dir, 'dist');

    const logPath = join(dir, 'watch.log');
    const errPath = join(dir, 'watch.err');
    const proc = spawnWatchJson(
      ['--bundle', join(dir, 'index.ts'), '--outdir', outDir],
      dir,
      logPath,
      errPath,
    );

    await waitForEvent(logPath, (e) => e.type === 'ready', 10000, errPath);
    const beforeRebuilds = readEvents(logPath).filter((e) => e.type === 'rebuild').length;
    // 초기 ready 후 entry 변경 — rebuild 만 와야 함.
    writeFileSync(join(dir, 'index.ts'), 'export const x = 2;');

    try {
      // rebuild 가 ready 외에 추가로 발생할 때까지 기다림.
      const start = Date.now();
      let extraRebuild = false;
      while (Date.now() - start < 5000) {
        const events = readEvents(logPath);
        if (events.filter((e) => e.type === 'rebuild').length > beforeRebuilds) {
          extraRebuild = true;
          break;
        }
        await new Promise((r) => setTimeout(r, 50));
      }
      expect(extraRebuild).toBe(true);
      // restart 이벤트 없어야 함.
      expect(readEvents(logPath).some((e) => e.type === 'restart')).toBe(false);
    } finally {
      await stopSpawnedProcess(proc);
    }

    rmSync(dir, { recursive: true, force: true });
  }, 15000);
});
