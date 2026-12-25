import { describe, test, expect, afterEach } from 'bun:test';
import { createFixture, ZNTC_BIN } from './helpers';
import { join } from 'node:path';
import { runInNewContext } from 'node:vm';

// dev server 테스트는 서버를 백그라운드로 시작하고 HTTP 요청으로 검증
async function startDevServer(
  args: string[],
  opts: { timeout?: number } = {},
): Promise<{ proc: ReturnType<typeof Bun.spawn>; port: number; kill: () => Promise<void> }> {
  const proc = Bun.spawn({
    cmd: [ZNTC_BIN, ...args],
    stdout: 'pipe',
    stderr: 'pipe',
  });

  // 서버 시작 대기
  await new Promise((r) => setTimeout(r, opts.timeout ?? 2000));

  // stderr에서 포트 추출
  const port = args.includes('--port') ? Number.parseInt(args[args.indexOf('--port') + 1]) : 12300;

  return {
    proc,
    port,
    kill: async () => {
      proc.kill();
      await proc.exited;
    },
  };
}

describe('Dev Server', () => {
  let cleanup: (() => Promise<void>) | undefined;
  let killServer: (() => Promise<void>) | undefined;

  afterEach(async () => {
    if (killServer) {
      await killServer();
      killServer = undefined;
    }
    if (cleanup) {
      await cleanup();
      cleanup = undefined;
    }
  });

  test('serves bundle on default port 12300', async () => {
    const fixture = await createFixture({
      'index.ts': `console.log("hello");`,
    });
    cleanup = fixture.cleanup;

    const server = await startDevServer(['--serve', '--bundle', join(fixture.dir, 'index.ts')]);
    killServer = server.kill;

    const res = await fetch(`http://localhost:${server.port}/bundle.js`);
    expect(res.status).toBe(200);
    const text = await res.text();
    expect(text).toContain('hello');
  });

  test('--port changes listen port', async () => {
    const fixture = await createFixture({
      'index.ts': `console.log("custom-port");`,
    });
    cleanup = fixture.cleanup;

    const server = await startDevServer([
      '--serve',
      '--bundle',
      join(fixture.dir, 'index.ts'),
      '--port',
      '12399',
    ]);
    killServer = server.kill;

    const res = await fetch(`http://localhost:12399/bundle.js`);
    expect(res.status).toBe(200);
    const text = await res.text();
    expect(text).toContain('custom-port');
  });

  test('the bundle follows the options of a build', async () => {
    const fixture = await createFixture({
      'src/main.js':
        "import a from 'ali';\nimport text from './note.foo';\nconsole.log(MODE, a, text, INJECTED);\nDEV: console.log('dropped');\nconsole.log(typeof OUTSIDE);",
      'ali.js': "export default 'aliased';",
      'src/note.foo': 'a note',
      'inject.js': "export const INJECTED = 'injected';",
      'first.js': "console.log('first');",
    });
    cleanup = fixture.cleanup;
    const path = (name: string) => join(fixture.dir, name);
    const server = await startDevServer([
      '--serve',
      '--bundle',
      path('src/main.js'),
      '--port',
      '12391',
      '--define:MODE="mode"',
      `--alias:ali=${path('ali.js')}`,
      '--loader:.foo=text',
      `--inject:${path('inject.js')}`,
      `--run-before-main=${path('first.js')}`,
      '--drop-labels=DEV',
    ]);
    killServer = server.kill;
    const code = await (await fetch(`http://localhost:${server.port}/bundle.js`)).text();
    const lines: string[] = [];
    const page = {
      console: { ...console, log: (...text: unknown[]) => lines.push(text.join(' ')) },
    };
    runInNewContext(code, page);
    expect(lines).toEqual(['first', 'mode aliased a note injected', 'undefined']);
  });

  test('serves static files', async () => {
    const fixture = await createFixture({
      'hello.txt': 'static content',
    });
    cleanup = fixture.cleanup;

    const server = await startDevServer(['--serve', fixture.dir, '--port', '12398']);
    killServer = server.kill;

    const res = await fetch(`http://localhost:12398/hello.txt`);
    expect(res.status).toBe(200);
    const text = await res.text();
    expect(text).toContain('static content');
  });

  test('returns 404 for missing files', async () => {
    const fixture = await createFixture({
      'index.html': '<h1>home</h1>',
    });
    cleanup = fixture.cleanup;

    const server = await startDevServer(['--serve', fixture.dir, '--port', '12397']);
    killServer = server.kill;

    const res = await fetch(`http://localhost:12397/nonexistent.js`);
    expect(res.status).toBe(404);
  });

  test('CORS headers are present', async () => {
    const fixture = await createFixture({
      'index.ts': `console.log(1);`,
    });
    cleanup = fixture.cleanup;

    const server = await startDevServer([
      '--serve',
      '--bundle',
      join(fixture.dir, 'index.ts'),
      '--port',
      '12396',
    ]);
    killServer = server.kill;

    const origin = 'http://localhost:3000';
    const res = await fetch(`http://localhost:12396/bundle.js`, { headers: { origin } });
    expect(res.headers.get('access-control-allow-origin')).toBe(origin);
  });

  test('--proxy forwards requests to backend', async () => {
    // 간단한 백엔드 서버 시작
    const backendServer = Bun.serve({
      port: 18080,
      fetch() {
        return new Response(JSON.stringify({ message: 'from backend' }), {
          headers: { 'Content-Type': 'application/json' },
        });
      },
    });

    const fixture = await createFixture({
      'index.ts': `console.log("proxy-test");`,
    });
    cleanup = async () => {
      backendServer.stop();
      await fixture.cleanup();
    };

    const server = await startDevServer([
      '--serve',
      '--bundle',
      join(fixture.dir, 'index.ts'),
      '--port',
      '12395',
      '--proxy',
      '/api=http://127.0.0.1:18080',
    ]);
    killServer = server.kill;

    const res = await fetch(`http://localhost:12395/api/data`);
    expect(res.status).toBe(200);
    const json = await res.json();
    expect(json.message).toBe('from backend');
  });

  test('--proxy passes request headers to backend', async () => {
    let receivedAuth = '';
    const backendServer = Bun.serve({
      port: 18081,
      fetch(req) {
        receivedAuth = req.headers.get('authorization') || '';
        return new Response('ok');
      },
    });

    const fixture = await createFixture({
      'index.ts': `console.log(1);`,
    });
    cleanup = async () => {
      backendServer.stop();
      await fixture.cleanup();
    };

    const server = await startDevServer([
      '--serve',
      '--bundle',
      join(fixture.dir, 'index.ts'),
      '--port',
      '12394',
      '--proxy',
      '/api=http://127.0.0.1:18081',
    ]);
    killServer = server.kill;

    await fetch(`http://localhost:12394/api/test`, {
      headers: { Authorization: 'Bearer token123' },
    });

    expect(receivedAuth).toBe('Bearer token123');
  });
});
