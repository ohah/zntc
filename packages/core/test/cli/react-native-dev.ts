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
  execSync,
  spawn,
  occupyPort,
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

  /** Starts a server in a project without flags for the entry, the platform or the port. */
  function startPlain(root: string, port: number, ...flags: string[]) {
    return spawn(RUNTIME, [CLI, 'dev', '--platform=react-native', '--no-interactive', ...flags], {
      cwd: root,
      detached: process.platform !== 'win32',
      stdio: ['ignore', 'pipe', 'pipe'],
      env: { ...process.env, RCT_METRO_PORT: String(port) },
    });
  }

  test('finds the entry of each platform and builds only what an app asks for', async () => {
    const root = join(dir, 'plain');
    mkdirSync(root);
    writeFileSync(join(root, 'index.ios.js'), 'console.log("for ios");');
    writeFileSync(join(root, 'index.js'), 'console.log("for the rest");');
    const port = await findFreePort();
    const proc = startPlain(root, port);
    let stdout = '';
    proc.stdout?.on('data', (chunk) => {
      stdout += String(chunk);
    });
    // The IPv4 address, which is all that an Android emulator can reach.
    const load = (platform: string) =>
      fetch(`http://127.0.0.1:${port}/index.bundle?platform=${platform}`).then((r) => r.text());
    try {
      await waitForText(() => stdout, 'listening on http://localhost:' + port, 10000);
      expect(stdout).not.toContain('BUNDLE');
      expect(await load('android')).toContain('for the rest');
      expect(stdout).toContain('[android]');
      expect(stdout).not.toContain('[ios]');
      expect(await load('ios')).toContain('for ios');

      // LogBox asks for the source of every frame. The package has to bring a source map reader.
      const text = await load('ios');
      const line = text.split('\n').findIndex((code) => code.includes('"for ios"')) + 1;
      const file = `http://127.0.0.1:${port}/index.bundle?platform=ios`;
      const frame = { file, lineNumber: line, column: 0, methodName: 'global' };
      const response = await fetch(`http://127.0.0.1:${port}/symbolicate?platform=ios`, {
        method: 'POST',
        body: JSON.stringify({ stack: [frame] }),
      });
      const { stack, codeFrame } = await response.json();
      expect(stack[0].file).toEndWith('/plain/index.ios.js');
      expect(codeFrame.content).toBe('> 1 | console.log("for ios");\n    | ^');

      const second = runCli(['dev', '--platform=react-native', `--port=${port}`], { cwd: root });
      expect(second.stdout).toContain(`already runs on port ${port}`);
      expect(second.exitCode).toBe(0);
      const args = ['dev', '--platform=react-native', 'src/index.ts', `--port=${port}`];
      const other = runCli(args, { cwd: dir });
      expect(other.stderr).toContain(`port ${port} is used by the dev server of `);
      expect(other.exitCode).toBe(1);
    } finally {
      await stopSpawnedProcess(proc);
    }
  }, 20000);

  test('an empty --host= leaves the address to the config', async () => {
    const root = join(dir, 'host');
    mkdirSync(root);
    writeFileSync(join(root, 'index.js'), '1;');
    writeFileSync(join(root, 'zntc.config.json'), '{"server":{"host":"127.0.0.1"}}');
    const port = await findFreePort();
    const proc = startPlain(root, port, '--host=');
    let stdout = '';
    proc.stdout?.on('data', (chunk) => {
      stdout += String(chunk);
    });
    try {
      await waitForText(() => stdout, 'listening on http://127.0.0.1:' + port, 10000);
    } finally {
      await stopSpawnedProcess(proc);
    }
  });

  test('speaks https with a certificate, also in the links of the bundle', async () => {
    const root = join(dir, 'https');
    mkdirSync(root);
    writeFileSync(join(root, 'index.js'), '1;');
    execSync(
      'openssl req -x509 -newkey rsa:2048 -keyout key.pem -out cert.pem -days 1 -nodes -subj "/CN=localhost" 2>/dev/null',
      { cwd: root },
    );
    const port = await findFreePort();
    const tls = ['--certfile', 'cert.pem', '--keyfile', 'key.pem'];
    const proc = startPlain(root, port, ...tls);
    try {
      await waitForServer(port, 100, 100, 'https');
      const response = await fetch(`https://localhost:${port}/index.bundle?platform=ios`, {
        tls: { rejectUnauthorized: false },
      } as RequestInit);
      const bundle = await response.text();
      expect(bundle).toContain(`//# sourceMappingURL=https://localhost:${port}/index.map`);
      expect(bundle).toContain(`//# sourceURL=https://localhost:${port}/index.bundle`);
      const second = ['dev', '--platform=react-native', `--port=${port}`, ...tls];
      expect(runCli(second, { cwd: root }).stdout).toContain('already runs on port');
    } finally {
      await stopSpawnedProcess(proc);
    }
  }, 20000);

  test('a port that something else uses is an error', async () => {
    const port = await findFreePort();
    const release = await occupyPort(port);
    try {
      const args = ['dev', '--platform=react-native', 'src/index.ts', `--port=${port}`];
      const { stderr, exitCode } = runCli(args, { cwd: dir });
      expect(stderr).toContain(`port ${port} is used by another process`);
      expect(exitCode).toBe(1);
    } finally {
      await release();
    }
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
