import {
  describe,
  test,
  expect,
  beforeAll,
  afterAll,
  mkdtempSync,
  writeFileSync,
  rmSync,
  mkdirSync,
  tmpdir,
  join,
  runCli,
  CLI,
  RUNTIME,
  findFreePort,
  spawn,
  stopSpawnedProcess,
  waitForServer,
  waitForText,
} from './helpers';

describe('CLI: dev --platform=react-native (#2605 PR #J)', () => {
  let dir: string;

  beforeAll(() => {
    dir = mkdtempSync(join(tmpdir(), 'zntc-cli-rn-dev-'));
    mkdirSync(join(dir, 'src'), { recursive: true });
    writeFileSync(join(dir, 'src', 'index.ts'), 'console.log("rn-dev");');
  });

  afterAll(() => rmSync(dir, { recursive: true, force: true }));

  test('entry 누락 시 친화 에러 메시지 + exit 1', () => {
    const { exitCode, stderr } = runCli(['--dev', '--platform=react-native', '--rn-platform=ios']);
    expect(exitCode).toBe(1);
    expect(stderr).toContain('entry');
  });

  test('reloads an inherited server option while a Metro client is connected', async () => {
    const port = await findFreePort();
    const root = join(dir, 'src');
    const config = join(root, 'zntc.config.json');
    const base = join(dir, 'base.mjs');
    const writeBase = (name: string) =>
      writeFileSync(
        base,
        `export default {server: {rewriteRequestUrl: url => url.replace('/${name}', '/status')}};`,
      );
    writeFileSync(config, '{"extends":"../base.mjs"}');
    writeBase('before');
    const proc = spawn(
      RUNTIME,
      [CLI, 'dev', 'src/index.ts', '--platform=react-native', '--no-interactive', '--port=' + port],
      {
        cwd: dir,
        detached: process.platform !== 'win32',
        stdio: ['ignore', 'ignore', 'pipe'],
      },
    );
    let stderr = '';
    proc.stderr?.on('data', (chunk) => {
      stderr += String(chunk);
    });
    const status = (name: string) =>
      fetch(`http://localhost:${port}/${name}`).then((r) => r.text());
    let ws: WebSocket | undefined;
    try {
      await waitForServer(port);
      expect(await status('before')).toBe('packager-status:running');
      const client = new WebSocket(`ws://localhost:${port}/hot`);
      ws = client;
      await new Promise<void>((resolve, reject) => {
        client.onopen = () => resolve();
        client.onerror = () => reject(new Error('Metro connection failed'));
      });
      writeBase('after');
      await waitForText(() => stderr, 'restarting CLI', 5000);
      await waitForText(() => String(client.readyState), String(WebSocket.CLOSED), 5000);
      await waitForServer(port);
      expect(await status('after')).toBe('packager-status:running');
      expect(await status('before')).not.toBe('packager-status:running');
    } finally {
      ws?.close();
      await stopSpawnedProcess(proc);
    }
  }, 20000);

  test.skip('@zntc/react-native 미설치 환경 → friendly error (production npm publish e2e)', () => {
    // workspace 환경에서는 RN 패키지가 install 됨 → lazy load 항상 성공. peer
    // 미설치 환경 검증은 npm publish 후 별도 e2e 환경에서.
  });
});
