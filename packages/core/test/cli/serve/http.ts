import {
  describe,
  expect,
  findFreePort,
  join,
  mkdtempSync,
  mkdirSync,
  rmSync,
  spawn,
  test,
  tmpdir,
  waitForServer,
  writeFileSync,
  CLI,
  RUNTIME,
} from '../helpers';

describe('CLI: serve', () => {
  test('bundle serve publishes the initial build and watches dependencies outside the served root', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-cli-serve-watch-'));
    const served = join(dir, 'public');
    mkdirSync(served);
    const entry = join(dir, 'app.js');
    const dep = join(dir, 'dep.js');
    writeFileSync(entry, 'import "./dep.js";');
    writeFileSync(dep, 'console.log("BEFORE");');
    const port = await findFreePort();
    const proc = spawn(RUNTIME, [CLI, '--bundle', entry, '--serve', served, `--port=${port}`], {
      cwd: dir,
    });
    const url = `http://localhost:${port}/bundle.js`;
    try {
      await waitForServer(port);
      expect(await fetch(url).then((r) => r.text())).toContain('BEFORE');
      writeFileSync(dep, 'console.log("AFTER");');
      let js = '';
      for (let i = 0; i < 50 && !js.includes('AFTER'); i++) {
        await new Promise((r) => setTimeout(r, 70));
        js = await fetch(url).then((r) => r.text());
      }
      expect(js).toContain('AFTER');
    } finally {
      proc.kill();
      await new Promise<void>((r) => {
        if (proc.exitCode !== null || proc.signalCode !== null) r();
        else proc.once('exit', () => r());
      });
      rmSync(dir, { recursive: true, force: true });
    }
  }, 16000);

  test('정적 파일 서빙', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-cli-serve-'));
    writeFileSync(join(dir, 'index.html'), '<h1>Hello</h1>');

    const port = await findFreePort();
    const proc = spawn(RUNTIME, [CLI, '--serve', dir, `--port=${port}`]);

    await waitForServer(port);

    try {
      const res = await fetch(`http://localhost:${port}/`);
      expect(res.status).toBe(200);
      const text = await res.text();
      expect(text).toContain('<h1>Hello</h1>');

      // 없는 파일 → 404
      const res404 = await fetch(`http://localhost:${port}/nonexistent`);
      expect(res404.status).toBe(404);
    } finally {
      proc.kill();
    }

    rmSync(dir, { recursive: true, force: true });
  });

  test('CORS 헤더 포함', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-cli-cors-'));
    writeFileSync(join(dir, 'index.html'), '<h1>Test</h1>');

    const port = await findFreePort();
    const proc = spawn(RUNTIME, [CLI, '--serve', dir, `--port=${port}`]);
    await new Promise((r) => setTimeout(r, 500));

    try {
      const origin = 'http://localhost:3000';
      const res = await fetch(`http://localhost:${port}/`, { headers: { origin } });
      expect(res.headers.get('Access-Control-Allow-Origin')).toBe(origin);
    } finally {
      proc.kill();
    }

    rmSync(dir, { recursive: true, force: true });
  });
});
