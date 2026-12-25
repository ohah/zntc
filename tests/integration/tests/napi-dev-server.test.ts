// NAPI startDevServer / stopDevServer — in-process HTTP & HTTPS dev server.
//
// 시나리오:
//   1. mkdtemp 으로 임시 root + index.html.
//   2. startDevServer({rootDir, port, ...}) → handle.
//   3. fetch http://host:port/index.html → 200 + body.
//   4. stopDevServer(handle) — graceful shutdown.
//   5. HTTPS 변형 — self-signed cert + NODE_TLS_REJECT_UNAUTHORIZED=0 으로 fetch.
//
// 메모리 가이드: 반드시 tests/integration 디렉토리에서 `bun test`.

import { describe, test, expect, beforeAll, afterAll } from 'bun:test';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { execSync } from 'node:child_process';
import { get } from 'node:http';
import { connect } from 'node:net';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { createRequire } from 'node:module';

const repoRoot = resolve(__dirname, '..', '..', '..');
const requireFromHere = createRequire(__filename);
const native: any = requireFromHere(join(repoRoot, 'zig-out', 'lib', 'zntc.node'));

let tmpRoot: string;
let certPath: string;
let keyPath: string;

// 16xxx range — 시스템 사용 적은 port. 동시 실행 시 충돌 없게 test 별 다른 port.
let nextPort = 16400;
function reservePort(): number {
  return nextPort++;
}

beforeAll(() => {
  tmpRoot = mkdtempSync(join(tmpdir(), 'zntc-napi-serve-'));
  writeFileSync(join(tmpRoot, 'index.html'), '<h1>NAPI serve OK</h1>');
  certPath = join(tmpRoot, 'cert.pem');
  keyPath = join(tmpRoot, 'key.pem');
  execSync(
    `openssl req -x509 -newkey rsa:2048 -keyout ${keyPath} -out ${certPath} -days 1 -nodes -subj "/CN=localhost" 2>/dev/null`,
  );
});

afterAll(() => {
  if (tmpRoot) rmSync(tmpRoot, { recursive: true, force: true });
});

async function waitUntilReady(url: string, timeoutMs = 5000): Promise<void> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    try {
      const res = await fetch(url);
      if (res.status === 200) return;
    } catch {
      // not ready yet
    }
    await new Promise((r) => setTimeout(r, 50));
  }
  throw new Error(`server at ${url} not ready within ${timeoutMs}ms`);
}

describe('NAPI startDevServer / stopDevServer', () => {
  test('exports 존재', () => {
    expect(typeof native.startDevServer).toBe('function');
    expect(typeof native.stopDevServer).toBe('function');
  });

  test('allowedHosts adds names the server answers to', async () => {
    const port = reservePort();
    const handle = native.startDevServer({ rootDir: tmpRoot, port, allowedHosts: ['a.example'] });
    try {
      await waitUntilReady(`http://127.0.0.1:${port}/index.html`);
      const statusFor = (host: string) =>
        new Promise<number>((resolve, reject) => {
          const request = { port, host: '127.0.0.1', headers: { host } };
          get(request, (res) => resolve(res.resume().statusCode!)).on('error', reject);
        });
      expect(await statusFor('a.example')).toBe(200);
      expect(await statusFor('b.example')).toBe(403);
    } finally {
      native.stopDevServer(handle);
    }
  });

  test('HTTP — start → fetch index.html (200, body) → stop', async () => {
    const port = reservePort();
    const handle = native.startDevServer({ rootDir: tmpRoot, port, host: '127.0.0.1' });
    expect(typeof handle).toBe('object');
    try {
      await waitUntilReady(`http://127.0.0.1:${port}/index.html`);
      const res = await fetch(`http://127.0.0.1:${port}/index.html`);
      expect(res.status).toBe(200);
      const body = await res.text();
      expect(body.trim()).toBe('<h1>NAPI serve OK</h1>');
    } finally {
      native.stopDevServer(handle);
    }
  });

  test('HTTPS — cert + key 양쪽 줘서 BoringSSL listener', async () => {
    const port = reservePort();
    const handle = native.startDevServer({
      rootDir: tmpRoot,
      port,
      host: '127.0.0.1',
      certPath,
      keyPath,
    });
    try {
      // self-signed cert 라 verify off.
      const origRejectUnauth = process.env.NODE_TLS_REJECT_UNAUTHORIZED;
      process.env.NODE_TLS_REJECT_UNAUTHORIZED = '0';
      try {
        await waitUntilReady(`https://127.0.0.1:${port}/index.html`);
        const res = await fetch(`https://127.0.0.1:${port}/index.html`);
        expect(res.status).toBe(200);
        const body = await res.text();
        expect(body.trim()).toBe('<h1>NAPI serve OK</h1>');
      } finally {
        if (origRejectUnauth == null) delete process.env.NODE_TLS_REJECT_UNAUTHORIZED;
        else process.env.NODE_TLS_REJECT_UNAUTHORIZED = origRejectUnauth;
      }
    } finally {
      native.stopDevServer(handle);
    }
  });

  test('stopDevServer idempotent — 두 번 호출해도 throw 없음', () => {
    const port = reservePort();
    const handle = native.startDevServer({ rootDir: tmpRoot, port, host: '127.0.0.1' });
    native.stopDevServer(handle);
    expect(() => native.stopDevServer(handle)).not.toThrow();
  });

  test('cert 만 주고 key 없음 → throw "both"', () => {
    const port = reservePort();
    expect(() =>
      native.startDevServer({ rootDir: tmpRoot, port, host: '127.0.0.1', certPath }),
    ).toThrow(/both/);
  });

  test('rootDir 누락 → throw "rootDir"', () => {
    expect(() => (native.startDevServer as any)({})).toThrow(/rootDir/);
  });

  test('options 누락 → throw "options object"', () => {
    expect(() => (native.startDevServer as any)()).toThrow(/options object/);
  });

  test('non-object handle → stopDevServer throw "handle"', () => {
    expect(() => (native.stopDevServer as any)({ fake: true })).toThrow(/handle/);
    expect(() => (native.stopDevServer as any)(null)).toThrow(/handle/);
  });

  test('port 65536+ → throw (PR-G3: 0 은 OS-assigned 으로 허용)', () => {
    expect(() => native.startDevServer({ rootDir: tmpRoot, port: 70000 })).toThrow(/port/);
  });

  test('port 가 string 등 non-number → throw (F4 type check)', () => {
    expect(() => native.startDevServer({ rootDir: tmpRoot, port: '5173' as any })).toThrow(/port/);
  });

  test('concurrent handles — 두 개 동시 실행 + 독립 stop (F9)', async () => {
    const portA = reservePort();
    const portB = reservePort();
    const handleA = native.startDevServer({ rootDir: tmpRoot, port: portA, host: '127.0.0.1' });
    const handleB = native.startDevServer({ rootDir: tmpRoot, port: portB, host: '127.0.0.1' });
    try {
      await waitUntilReady(`http://127.0.0.1:${portA}/index.html`);
      await waitUntilReady(`http://127.0.0.1:${portB}/index.html`);
      const [resA, resB] = await Promise.all([
        fetch(`http://127.0.0.1:${portA}/index.html`),
        fetch(`http://127.0.0.1:${portB}/index.html`),
      ]);
      expect(resA.status).toBe(200);
      expect(resB.status).toBe(200);
      // A 만 stop 후에도 B 는 작동.
      native.stopDevServer(handleA);
      const resBAfter = await fetch(`http://127.0.0.1:${portB}/index.html`);
      expect(resBAfter.status).toBe(200);
    } finally {
      native.stopDevServer(handleB);
    }
  });

  test('port 0 (OS-assigned ephemeral) + getDevServerPort — 실 bound port 조회 (PR-G3)', async () => {
    const handle = native.startDevServer({ rootDir: tmpRoot, port: 0, host: '127.0.0.1' });
    try {
      const port = native.getDevServerPort(handle);
      expect(typeof port).toBe('number');
      // F1 fix detector: race (stale read) 시 0 반환되면 즉시 fail.
      expect(port).not.toBe(0);
      expect(port).toBeGreaterThan(1024);
      expect(port).toBeLessThan(65536);
      await waitUntilReady(`http://127.0.0.1:${port}/index.html`);
      const res = await fetch(`http://127.0.0.1:${port}/index.html`);
      expect(res.status).toBe(200);
    } finally {
      native.stopDevServer(handle);
    }
  });

  test('getDevServerPort 가 stopped handle 에 throw', () => {
    const port = reservePort();
    const handle = native.startDevServer({ rootDir: tmpRoot, port, host: '127.0.0.1' });
    native.stopDevServer(handle);
    expect(() => native.getDevServerPort(handle)).toThrow(/stopped/);
  });

  test('getDevServerPort 가 non-handle 에 throw', () => {
    expect(() => (native.getDevServerPort as any)({})).toThrow(/handle/);
    expect(() => (native.getDevServerPort as any)(null)).toThrow(/handle/);
  });

  test('quiet:false → banner stderr 출력 (PR-G3 quiet 기능 — 명시 false)', () => {
    // 본 test 는 stderr capture 가 어려우니 동작 자체만 검증 (throw 없음).
    const port = reservePort();
    const handle = native.startDevServer({
      rootDir: tmpRoot,
      port,
      host: '127.0.0.1',
      quiet: false,
    });
    native.stopDevServer(handle);
  });

  test('blocked connection 이 stop 을 2s deinit timeout 으로 막지 않음 (#4066)', async () => {
    // 원시 소켓으로 연결만 하고 *불완전한* 요청을 보냄 → 서버 handleConnection 이 receiveHead 에서
    // 블록(결정적 — bun fetch keep-alive 의미에 의존 안 함). 수정 전: shutdown 이 listen 만 깨우고
    // 기존 connection 은 못 깨워 deinit 가 2s timeout 까지 대기(+ UAF 위험). 수정 후: shutdown(.both)
    // 로 blocked read 즉시 EOF → 빠른 종료. 정적 모드(no entry)라 watch join(~500ms)도 없어 측정 깔끔.
    const port = reservePort();
    const handle = native.startDevServer({
      rootDir: tmpRoot,
      port,
      host: '127.0.0.1',
      quiet: true,
    });
    let sock: ReturnType<typeof connect> | undefined;
    try {
      await waitUntilReady(`http://127.0.0.1:${port}/index.html`);
      sock = connect({ host: '127.0.0.1', port });
      sock.on('error', () => {}); // shutdown 시 ECONNRESET 등 무시
      await new Promise<void>((res, rej) => {
        sock!.once('connect', () => res());
        sock!.once('error', rej);
      });
      sock.write('GET /index.html HTTP/1.1\r\n'); // 헤더 미완성 → 서버는 blank line 까지 더 읽으려 블록
      await new Promise((r) => setTimeout(r, 150)); // 서버 accept + handleConnection read 블록할 시간
      const t0 = Date.now();
      native.stopDevServer(handle);
      const dt = Date.now() - t0;
      expect(dt).toBeLessThan(1500); // 수정 전이면 ~2000ms(timeout), 수정 후 수백 ms
    } finally {
      if (sock) sock.destroy();
      native.stopDevServer(handle); // idempotent — finally 안전망
    }
  });

  // GC-only cleanup (no explicit stopDevServer) — finalize callback 가 자동 정리한다는
  // 점은 코드 review 로만 검증. Bun.gc(true) 가 NAPI external finalizer 를 동기 실행
  // 보장 안 해서 timing 의존 test 는 flaky. 본 인프라 의 contract:
  //   - finalizeHandle 가 handle.shutdown() (server.shutdown + thread.join + deinit + free) +
  //     native_alloc.destroy(handle) 호출.
  //   - stopped atomic flag 가 명시 stop 과 finalizer 의 race 차단.
  // production 사용자에게는 명시 stopDevServer 권장 — finalize 는 GC safety net.
});

// #4063 회귀 + PR-5 통합: entry 모드(번들링 + watch thread) start→fetch→stop 이 좀비 watch
// thread 로 인한 teardown segfault 없이 완료되는지 + lazyCompilation 옵션이 lazy 모드를
// 켜는지 동시 검증. 예전엔 watch thread 가 detach 라 deinit frees 후에도 살아 self.* UAF
// (segfault 0xF0) → 본 describe 가 멀티-사이클로 그 경로를 밟는다(크래시 시 rc=139).
describe('NAPI startDevServer — entry 모드 teardown(#4063) + lazyCompilation(PR-5)', () => {
  let lazyRoot: string;
  let entryAbs: string;

  beforeAll(() => {
    lazyRoot = mkdtempSync(join(tmpdir(), 'zntc-lazy-opt-'));
    writeFileSync(join(lazyRoot, 'heavy.ts'), "export const h = 'HEAVY_LAZY_MARKER';\n");
    writeFileSync(
      join(lazyRoot, 'entry.ts'),
      "async function go(){ const m = await import('./heavy'); console.log(m.h); }\ngo();\n",
    );
    writeFileSync(join(lazyRoot, 'index.html'), '<script type="module" src="/bundle.js"></script>');
    entryAbs = join(lazyRoot, 'entry.ts');
  });

  afterAll(() => {
    if (lazyRoot) rmSync(lazyRoot, { recursive: true, force: true });
  });

  async function fetchBundle(opts: Record<string, unknown>): Promise<string> {
    const handle = native.startDevServer({
      rootDir: lazyRoot,
      port: 0,
      host: '127.0.0.1',
      entry: entryAbs,
      quiet: true,
      ...opts,
    });
    try {
      const port = native.getDevServerPort(handle);
      await waitUntilReady(`http://127.0.0.1:${port}/bundle.js`);
      const res = await fetch(`http://127.0.0.1:${port}/bundle.js`, {
        headers: { Connection: 'close' },
      });
      expect(res.status).toBe(200);
      return await res.text();
    } finally {
      native.stopDevServer(handle);
      // watch thread join 이 끝났는지(좀비 부재) 확인할 시간 — 예전이면 이 창에서 crash.
      await new Promise((r) => setTimeout(r, 600));
    }
  }

  test('lazyCompilation:true → 동적 청크 지연(__zntc_load_chunk), heavy 본문 미포함', async () => {
    const lazy = await fetchBundle({ lazyCompilation: true });
    expect(lazy).toContain('__zntc_load_chunk(');
    expect(lazy).toContain('__zntc_register');
    expect(lazy).not.toContain('HEAVY_LAZY_MARKER'); // 미파싱 seed → 본문 없음
  });

  test('lazyCompilation 미지정(기본 false) → 단일 번들에 heavy 인라인', async () => {
    const eager = await fetchBundle({});
    expect(eager).toContain('HEAVY_LAZY_MARKER'); // 인라인(지연 안 함)
  });

  test('entry 모드 반복 start/stop — 좀비 watch thread teardown segfault 없음(#4063)', async () => {
    // 여러 사이클 — 예전엔 detach 된 watch thread 가 다음 사이클/대기 중 freed 메모리 접근으로 crash
    // (rc=139). 크래시 없이 3 사이클을 돌고 **이후에도 네이티브 모듈이 정상 동작**하면(아래 마지막
    // 빌드가 유효 번들 반환) 좀비 thread 가 모듈 상태를 오염시키지 않았다는 신호.
    let last = '';
    for (let i = 0; i < 3; i++) {
      last = await fetchBundle({ lazyCompilation: i % 2 === 0 });
    }
    // 마지막 사이클은 lazyCompilation:true(i=2) → lazy 마커가 있어야 함 = 모듈 여전히 기능적.
    expect(last).toContain('__zntc_load_chunk(');
  });
});
