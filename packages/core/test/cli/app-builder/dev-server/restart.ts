import {
  CLI,
  RUNTIME,
  describe,
  expect,
  findFreePort,
  join,
  mkdirSync,
  mkdtempSync,
  rmSync,
  spawn,
  test,
  tmpdir,
  waitForServer,
  writeFileSync,
} from '../helpers';

describe('CLI: Vite-style app builder > dev server', () => {
  for (const runtime of [RUNTIME, 'bun']) {
    test(
      'dev restarts and reloads zntc.config changes with active HMR under ' + runtime,
      async () => {
        const dir = mkdtempSync(join(tmpdir(), 'zntc-app-dev-config-restart-'));
        mkdirSync(join(dir, 'src'), { recursive: true });
        writeFileSync(
          join(dir, 'index.html'),
          '<script type="module" src="/src/main.ts"></script>',
        );
        writeFileSync(
          join(dir, 'src', 'main.ts'),
          'document.body.textContent = __APP_LABEL__; console.log(__APP_LABEL__);',
        );
        const writeConfig = (label: string, file = 'zntc.config.json') => {
          writeFileSync(
            join(dir, file),
            JSON.stringify({ define: { __APP_LABEL__: JSON.stringify(label) } }),
          );
        };
        writeConfig('before');

        const port = await findFreePort();
        const proc = spawn(runtime, [CLI, 'dev', dir, `--port=${port}`], {
          cwd: dir,
          detached: true,
          stdio: ['ignore', 'pipe', 'pipe'],
        });
        let stderr = '';
        proc.stderr?.on('data', (chunk) => {
          stderr += String(chunk);
        });
        let ws: WebSocket | undefined;
        let stopped = false;

        async function waitForBundleText(expected: string) {
          const started = Date.now();
          while (Date.now() - started < 8000) {
            try {
              const js = await fetch(`http://localhost:${port}/bundle.js`).then((r) => r.text());
              if (js.includes(expected)) return js;
            } catch {
              // 서버가 재시작 중이면 잠깐 connection refused 가 날 수 있다.
            }
            await new Promise((r) => setTimeout(r, 100));
          }
          throw new Error(`bundle did not contain ${expected}\n${stderr}`);
        }

        try {
          await waitForServer(port);
          expect(await waitForBundleText('"before"')).toContain('"before"');
          // A browser keeps its upgraded socket open during a config save.
          // Waiting for a graceful HTTP shutdown alone must not stall restart.
          const client = new WebSocket(`ws://localhost:${port}/__hmr`);
          ws = client;
          await new Promise<void>((resolve, reject) => {
            client.onopen = () => resolve();
            client.onerror = () => reject(new Error('HMR connection failed'));
          });
          expect(client.readyState).toBe(WebSocket.OPEN);
          writeConfig('after');
          expect(await waitForBundleText('"after"')).toContain('"after"');
          expect(client.readyState).toBe(WebSocket.CLOSED);
          writeConfig('inherited', 'base.json');
          writeFileSync(join(dir, 'zntc.config.json'), '{"extends":"./base.json"}');
          expect(await waitForBundleText('"inherited"')).toContain('"inherited"');
          writeConfig('inherited-edit', 'base.json');
          expect(await waitForBundleText('"inherited-edit"')).toContain('"inherited-edit"');
          expect(stderr).toContain('config');

          // A supervised replacement inherits the CLI pipes. Terminating
          // the original PID must close them after the last restart too.
          if (process.platform === 'darwin') {
            const closed = new Promise<void>((resolve) => proc.once('close', () => resolve()));
            expect(proc.kill('SIGTERM')).toBe(true);
            await closed;
            stopped = true;
          }
        } finally {
          ws?.close();
          if (proc.pid && !stopped) {
            try {
              process.kill(-proc.pid, 'SIGTERM');
            } catch {
              proc.kill();
            }
          }
          rmSync(dir, { recursive: true, force: true });
        }
      },
      15000,
    );
  }
});
