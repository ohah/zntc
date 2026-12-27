import { describe, test, expect, afterEach } from 'bun:test';
import { readFileSync, writeFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, ZNTC_JS_CLI } from './helpers';

// #4062 PR-B-2: JS dev 서버(`zntc dev`, app 모드)의 lazy on-demand 라우트.
// 게이트 = `zntc dev --lazy`(PR-C-3) 또는 env `ZNTC_LAZY=1`. native lazy 프리미티브(#4069/#4070 + #4071 watch parity)
// 위에 JS 서버가 얇게 on-demand 라우팅을 얹는다:
//   ① served index.html 의 `/bundle.js` → watch lazy entry 청크(`__zntc_load_chunk` 포함) alias
//   ② `/<stem>-<8hex>.js` → 감시기가 해당 청크를 실제로 썼을 때 응답
// 동적 import 타겟(heavy)은 emit-skip 되어 초기 디스크에 없고, 브라우저가 그 URL 을 요청할 때만 빌드된다.

async function waitForServer(port: number, timeoutMs = 15000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      const r = await fetch(`http://localhost:${port}/`);
      if (r.ok || r.status === 404) return;
    } catch {
      // 아직 listen 안 함
    }
    await new Promise((r) => setTimeout(r, 200));
  }
  throw new Error(`dev server did not start on port ${port}`);
}

describe('JS dev server lazy on-demand route (#4062 PR-B-2)', () => {
  let cleanup: (() => Promise<void>) | undefined;
  let proc: ReturnType<typeof Bun.spawn> | undefined;

  afterEach(async () => {
    if (proc) {
      proc.kill();
      await proc.exited;
      proc = undefined;
    }
    if (cleanup) {
      await cleanup();
      cleanup = undefined;
    }
  });

  test('--lazy → entry 가 __zntc_load_chunk, heavy 는 on-demand 로만 서빙', async () => {
    const fixture = await createFixture({
      'index.html': `<!doctype html><html><head><meta charset="utf-8"/><title>L</title></head><body><div id="root"></div><script type="module" src="/src/main.ts"></script></body></html>`,
      'src/main.ts': `async function go(){ const m = await import('./heavy'); document.getElementById('root')!.textContent = m.h; }\ngo();`,
      'src/heavy.ts': `export const h = 'HEAVY_LAZY_PRB2';`,
    });
    cleanup = fixture.cleanup;

    // 테스트 파일 간 충돌 회피용 고정-대역 포트(다른 dev-server 테스트와 분리).
    const port = 5390 + Math.floor(Math.random() * 40);
    proc = Bun.spawn({
      // PR-C-3: 정식 `--lazy` CLI 플래그로 게이트(env ZNTC_LAZY 는 비워 flag 단독 검증).
      cmd: ['bun', ZNTC_JS_CLI, 'dev', fixture.dir, '--port', String(port), '--lazy'],
      env: { ...process.env, ZNTC_LAZY: '' },
      stdout: 'pipe',
      stderr: 'pipe',
    });
    await waitForServer(port);

    // ① entry alias: served index.html 은 `/bundle.js` 를 참조 → watch lazy entry 청크여야.
    const indexHtml = await (await fetch(`http://localhost:${port}/`)).text();
    expect(indexHtml).toContain('src="/bundle.js"');

    const entryRes = await fetch(`http://localhost:${port}/bundle.js`);
    expect(entryRes.status).toBe(200);
    const entry = await entryRes.text();
    // 동적 청크 로더로 재작성됨(#4071 watch parity 핵심 가드).
    const m = entry.match(/__zntc_load_chunk\("([^"]+)"\)/);
    expect(m).not.toBeNull();
    const chunkUrl = m![1]; // 예: heavy-36529dae.js
    expect(chunkUrl).toMatch(/-[0-9a-f]{8}\.js$/);
    // heavy 본문은 미파싱 seed → entry 에 인라인 안 됨.
    expect(entry).not.toContain('HEAVY_LAZY_PRB2');
    // entry 는 cross-chunk require 로 heavy 모듈을 참조.
    const reqMatch = entry.match(/__zntc_require\("([^"]+)"\)/g) ?? [];
    expect(reqMatch.some((r) => r.includes('heavy'))).toBe(true);

    // An old server can leave a chunk at the same stable URL. Concurrent
    // first requests must see the watcher's new publication, even then.
    const file = join(fixture.dir, '.zntc-dev', chunkUrl);
    writeFileSync(file, 'STALE_CHUNK');
    const first = await Promise.all(
      Array.from({ length: 5 }, () => fetch(`http://localhost:${port}/${chunkUrl}`)),
    );
    for (const response of first) expect(response.status).toBe(200);
    const chunk = await first[0].text();
    expect(readFileSync(file, 'utf8')).toBe(chunk);
    for (const response of first.slice(1)) expect(await response.text()).toBe(chunk);
    expect(chunk).toContain('HEAVY_LAZY_PRB2'); // 본문 존재
    expect(chunk).toContain('__zntc_register'); // IIFE registry 로 등록
    // registry 키가 entry 의 require 키와 정합해야 런타임에 resolve 된다(cross-chunk 정합).
    expect(chunk).toMatch(/"heavy\.js":/);

    // 동시 요청 coalesce/직렬화 가드: 같은 청크 5건 동시 요청도 전부 동일 본문 200.
    const burst = await Promise.all(
      Array.from({ length: 5 }, () => fetch(`http://localhost:${port}/${chunkUrl}`)),
    );
    for (const res of burst) {
      expect(res.status).toBe(200);
      expect(await res.text()).toContain('HEAVY_LAZY_PRB2');
    }
  }, 30000);

  test('a failed lazy request cannot serve a stale chunk or strand a second request', async () => {
    const fixture = await createFixture({
      'index.html': '<script type="module" src="/main.js"></script>',
      'main.js': "import('./broken.js').then(console.log);",
      'broken.js': 'export const broken = ;',
    });
    cleanup = fixture.cleanup;
    const port = 5650 + Math.floor(Math.random() * 40);
    proc = Bun.spawn({
      cmd: ['bun', ZNTC_JS_CLI, 'dev', fixture.dir, '--port', String(port), '--lazy'],
      stdout: 'pipe',
      stderr: 'pipe',
    });
    await waitForServer(port);
    const origin = `http://localhost:${port}`;
    const entry = await (await fetch(origin + '/bundle.js')).text();
    const path = entry.match(/__zntc_load_chunk\("([^"]+)"\)/)![1];
    writeFileSync(join(fixture.dir, '.zntc-dev', path), 'STALE');
    for (let i = 0; i < 2; i++) {
      const response = await fetch(`${origin}/${path}`, { signal: AbortSignal.timeout(8000) });
      expect(response.status).toBe(503);
      expect(await response.text()).not.toContain('STALE');
    }
    writeFileSync(join(fixture.dir, 'broken.js'), 'export const value = "RECOVERED";');
    const deadline = Date.now() + 10000;
    while (Date.now() < deadline) {
      const response = await fetch(`${origin}/${path}`, { signal: AbortSignal.timeout(8000) });
      const text = await response.text();
      if (response.ok) {
        expect(text).toContain('RECOVERED');
        return;
      }
      await Bun.sleep(100);
    }
    throw new Error('the repaired route was not published');
  }, 40000);

  test('--lazy/ZNTC_LAZY 미설정 → 기존 단일 번들(heavy 인라인, on-demand 라우트 비활성)', async () => {
    const fixture = await createFixture({
      'index.html': `<!doctype html><html><head><meta charset="utf-8"/><title>E</title></head><body><div id="root"></div><script type="module" src="/src/main.ts"></script></body></html>`,
      'src/main.ts': `async function go(){ const m = await import('./heavy'); document.getElementById('root')!.textContent = m.h; }\ngo();`,
      'src/heavy.ts': `export const h = 'HEAVY_EAGER_BASELINE';`,
    });
    cleanup = fixture.cleanup;

    const port = 5430 + Math.floor(Math.random() * 40);
    proc = Bun.spawn({
      cmd: ['bun', ZNTC_JS_CLI, 'dev', fixture.dir, '--port', String(port)],
      // ZNTC_LAZY 미설정 — lazy 라우트/옵션 전부 no-op 이어야(단일 파일 dynamic import inline).
      env: { ...process.env, ZNTC_LAZY: '' },
      stdout: 'pipe',
      stderr: 'pipe',
    });
    await waitForServer(port);

    const entryRes = await fetch(`http://localhost:${port}/bundle.js`);
    expect(entryRes.status).toBe(200);
    const entry = await entryRes.text();
    // 기존 dev 기본: 단일 파일이라 동적 import 가 인라인됨 → heavy 본문이 entry 에 존재.
    expect(entry).toContain('HEAVY_EAGER_BASELINE');
    // lazy 로더 미사용.
    expect(entry).not.toContain('__zntc_load_chunk(');
  }, 30000);

  // PR-C-1: rebuild 후에도 lazy on-demand 라우트가 살아있고(seed 맵 갱신) 청크 캐시가 무효화돼
  // 편집된 seed 본문이 반영돼야 한다. onRebuild 가 captureLazyState(event) 로 seed 맵을
  // event.lazySeeds 로 다시 채우고 캐시를 비운다.
  test('--lazy → 파일 편집 rebuild 후 on-demand 청크가 새 본문 반영(캐시 무효화)', async () => {
    const fixture = await createFixture({
      'index.html': `<!doctype html><html><head><meta charset="utf-8"/><title>R</title></head><body><div id="root"></div><script type="module" src="/src/main.ts"></script></body></html>`,
      'src/main.ts': `async function go(){ const m = await import('./heavy'); document.getElementById('root')!.textContent = m.h; }\ngo();`,
      'src/heavy.ts': `export const h = 'HEAVY_V1';`,
    });
    cleanup = fixture.cleanup;

    const port = 5470 + Math.floor(Math.random() * 40);
    proc = Bun.spawn({
      cmd: ['bun', ZNTC_JS_CLI, 'dev', fixture.dir, '--port', String(port), '--lazy'],
      env: { ...process.env, ZNTC_LAZY: '' },
      stdout: 'pipe',
      stderr: 'pipe',
    });
    await waitForServer(port);

    // heavy 본문이 보이는지(entry 인라인 또는 동적 청크) — entry 를 재조회해 *현재* 청크 URL 로
    // 확인한다. 편집된 seed 는 hash 가 바뀔 수 있으므로(content-hash 승격) URL 을 고정하지 않는다.
    async function heavyBodyVisible(marker: string): Promise<boolean> {
      const e = await (await fetch(`http://localhost:${port}/bundle.js`)).text();
      if (e.includes(marker)) return true; // entry 에 인라인/승격
      const mm = e.match(/__zntc_load_chunk\("([^"]+)"\)/);
      if (!mm) return false;
      const c = await (await fetch(`http://localhost:${port}/${mm[1]}`)).text();
      return c.includes(marker);
    }

    expect(await heavyBodyVisible('HEAVY_V1')).toBe(true); // 초기 = V1

    // heavy 본문 편집 → rebuild. onRebuild 가 lazySeeds 로 seed 맵 갱신 + 청크 캐시 무효화.
    writeFileSync(join(fixture.dir, 'src/heavy.ts'), `export const h = 'HEAVY_V2';`);

    // rebuild 후 새 본문이 (현재 entry 가 가리키는 경로로) 보일 때까지 폴링(최대 ~8s).
    let ok = false;
    const deadline = Date.now() + 8000;
    while (Date.now() < deadline) {
      if (await heavyBodyVisible('HEAVY_V2')) {
        ok = true;
        break;
      }
      await new Promise((r) => setTimeout(r, 200));
    }
    expect(ok).toBe(true); // 캐시 무효화 + seed 맵 갱신 → 편집된 본문이 on-demand 로 반영
    expect(await heavyBodyVisible('HEAVY_V1')).toBe(false); // 옛 본문은 사라짐
  }, 30000);

  // 정밀(per-seed) 캐시 무효화: 동적 import 와 무관한 파일을 편집해 rebuild 가 나도, 그 lazy
  // 청크는 캐시에서 보존돼(변경 파일 ∩ 청크 moduleIds = ∅) 정상 서빙된다. 매 rebuild 전체 clear
  // 하던 동작은 무관한 편집에도 멀쩡한 청크를 버려 다음 요청이 cold build()(~수초)를 돌게 했다.
  test('--lazy → 무관한 파일 편집 rebuild 후에도 lazy 청크가 보존·정상 서빙', async () => {
    const fixture = await createFixture({
      'index.html': `<!doctype html><html><head><meta charset="utf-8"/><title>P</title></head><body><div id="root"></div><script type="module" src="/src/main.ts"></script></body></html>`,
      'src/main.ts':
        `import { s } from './sidecar';\n` +
        `async function go(){ const m = await import('./heavy'); document.getElementById('root')!.textContent = m.h + s; }\ngo();`,
      'src/sidecar.ts': `export const s = 'SIDE_A';`,
      'src/heavy.ts': `export const h = 'HEAVY_KEEP';`,
    });
    cleanup = fixture.cleanup;

    const port = 5510 + Math.floor(Math.random() * 40);
    proc = Bun.spawn({
      cmd: ['bun', ZNTC_JS_CLI, 'dev', fixture.dir, '--port', String(port), '--lazy'],
      env: { ...process.env, ZNTC_LAZY: '' },
      stdout: 'pipe',
      stderr: 'pipe',
    });
    await waitForServer(port);

    const entry = await (await fetch(`http://localhost:${port}/bundle.js`)).text();
    const chunkUrl = entry.match(/__zntc_load_chunk\("([^"]+)"\)/)![1];
    // heavy 청크를 한 번 요청 → 캐시에 적재(moduleIds 기억).
    expect(await (await fetch(`http://localhost:${port}/${chunkUrl}`)).text()).toContain(
      'HEAVY_KEEP',
    );

    // heavy 와 무관한 sidecar.ts 편집 → rebuild. heavy 청크의 moduleIds 에 sidecar 가 없어
    // 캐시 보존돼야 한다.
    writeFileSync(join(fixture.dir, 'src/sidecar.ts'), `export const s = 'SIDE_B';`);
    await new Promise((r) => setTimeout(r, 2500)); // rebuild flush

    // 보존된 heavy 청크가 여전히 올바른 본문을 서빙(무관한 편집이 망가뜨리지 않음).
    const after = await (await fetch(`http://localhost:${port}/${chunkUrl}`)).text();
    expect(after).toContain('HEAVY_KEEP');
    expect(after).not.toContain('SIDE_'); // heavy 청크엔 sidecar 가 섞이지 않음
  }, 30000);

  // #4079 PR-3 (dev materialize): lazy 청크를 한 번 요청하면 dev 서버가 watch 에 requestLazySeed
  // 를 호출 → worker 가 그 seed 를 force-parse 해 정식 청크로 outdir 에 emit 한다(이후 정적 서빙
  // + subtree 감시). 요청 전엔 emit-skip(디스크에 없음), 요청 후엔 디스크에 나타나야 한다.
  // ⚠️ 이 테스트는 *빌드된* @zntc/core(dist)의 `requestLazySeed` 래퍼 + 최신 NAPI 바이너리를
  // 요구한다(dist 는 gitignore — `bun run --cwd packages/core build:js` + `zig build napi`).
  // stale 시 `nativeWatchHandle.requestLazySeed` 가 undefined → `?.` no-op → materialize 안 됨.
  test('--lazy → lazy 청크 요청 시 watch 가 그 seed 를 materialize(디스크 emit)', async () => {
    const fixture = await createFixture({
      'index.html': `<!doctype html><html><head><meta charset="utf-8"/><title>M</title></head><body><div id="root"></div><script type="module" src="/src/main.ts"></script></body></html>`,
      'src/main.ts': `async function go(){ const m = await import('./heavy'); document.getElementById('root')!.textContent = m.h; }\ngo();`,
      'src/heavy.ts': `export const h = 'HEAVY_MAT';`,
    });
    cleanup = fixture.cleanup;
    const outdir = join(fixture.dir, '.zntc-dev');
    const heavyOnDisk = () => {
      try {
        return readdirSync(outdir).some((f) => /heavy-[0-9a-f]{8}\.js$/.test(f));
      } catch {
        return false;
      }
    };

    const port = 5550 + Math.floor(Math.random() * 40);
    proc = Bun.spawn({
      cmd: ['bun', ZNTC_JS_CLI, 'dev', fixture.dir, '--port', String(port), '--lazy'],
      env: { ...process.env, ZNTC_LAZY: '' },
      stdout: 'pipe',
      stderr: 'pipe',
    });
    await waitForServer(port);

    const entry = await (await fetch(`http://localhost:${port}/bundle.js`)).text();
    const chunkUrl = entry.match(/__zntc_load_chunk\("([^"]+)"\)/)![1];
    expect(heavyOnDisk()).toBe(false); // 요청 전 = emit-skip

    // lazy 청크 요청 → on-demand 즉시 서빙 + watch 에 requestLazySeed.
    expect(await (await fetch(`http://localhost:${port}/${chunkUrl}`)).text()).toContain(
      'HEAVY_MAT',
    );

    // watch 가 force-parse 해 디스크에 materialize 할 때까지 폴링(최대 ~8s).
    let materialized = false;
    const deadline = Date.now() + 8000;
    while (Date.now() < deadline) {
      if (heavyOnDisk()) {
        materialized = true;
        break;
      }
      await new Promise((r) => setTimeout(r, 200));
    }
    expect(materialized).toBe(true); // requestLazySeed → watch force-parse → 정식 청크 emit
    // materialize 후에도 그 URL 이 동일 본문을 서빙(PR-1 path-hash 안정 → 정적 서빙 전환 매끄러움).
    expect(await (await fetch(`http://localhost:${port}/${chunkUrl}`)).text()).toContain(
      'HEAVY_MAT',
    );
  }, 30000);
});
