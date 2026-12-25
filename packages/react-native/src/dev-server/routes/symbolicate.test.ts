import { describe, expect, test } from 'bun:test';
import { mkdtempSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import type { ServerResponse } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Readable } from 'node:stream';

import type { WatchHandle } from '@zntc/core';

import type { PlatformState, PlatformStateRegistry } from '../platform-state.ts';
import { handleSymbolicateRequest, isSymbolicateRoute } from './symbolicate.ts';

interface MockRes {
  statusCode?: number;
  payload?: unknown;
  writeHead(c: number): void;
  end(b: string): void;
}
function makeRes(): MockRes {
  return {
    writeHead(c) {
      this.statusCode = c;
    },
    end(b) {
      this.payload = JSON.parse(b);
    },
  };
}

function streamReq(json: string) {
  const r = new Readable({ read() {} });
  r.push(json);
  r.push(null);
  return r;
}

function makeState(
  bundleMap: string | null = null,
  updateMaps: Record<string, string> = {},
): PlatformState {
  return {
    platform: 'ios',
    outputDir: '/tmp',
    outputPath: '/tmp/b.js',
    handle: {
      stop() {},
      getBundleSourceMap: () => bundleMap,
      getHmrSourceMap: (id: string) => updateMaps[id] ?? null,
    } as unknown as WatchHandle,
    bundle: null,
    bundleStale: false,
    refreshBundle: async () => {},
    sourceMapCache: null,
    buildError: null,
    fileCount: 1,
    lastRebuildTime: 0,
  };
}

function fixedRegistry(state: PlatformState): PlatformStateRegistry {
  return {
    platforms: new Map([[state.platform, state]]),
    getOrCreate: () => state,
    async stopAll() {},
  };
}

describe('isSymbolicateRoute', () => {
  test('POST /symbolicate 매치', () =>
    expect(isSymbolicateRoute('/symbolicate', 'POST')).toBe(true));
  test('GET /symbolicate 미매치', () =>
    expect(isSymbolicateRoute('/symbolicate', 'GET')).toBe(false));
  test('/other 미매치', () => expect(isSymbolicateRoute('/other', 'POST')).toBe(false));
});

describe('handleSymbolicateRequest', () => {
  test('invalid JSON → 400', async () => {
    const res = makeRes();
    await handleSymbolicateRequest(
      streamReq('not json') as never,
      res as unknown as ServerResponse,
      new URL('http://x/symbolicate'),
      fixedRegistry(makeState()),
      'ios',
      '/proj',
      undefined,
    );
    expect(res.statusCode).toBe(400);
    expect(res.payload).toEqual({ error: 'Invalid JSON body' });
  });

  test('sourcemap 없음 → 200 + fallback (frame 그대로)', async () => {
    const res = makeRes();
    await handleSymbolicateRequest(
      streamReq(
        JSON.stringify({
          stack: [{ file: 'bundle.js', lineNumber: 5, column: 1, methodName: 'foo' }],
        }),
      ) as never,
      res as unknown as ServerResponse,
      new URL('http://x/symbolicate'),
      fixedRegistry(makeState(null)),
      'ios',
      '/proj',
      undefined,
    );
    expect(res.statusCode).toBe(200);
    expect(res.payload).toEqual({
      stack: [{ file: 'bundle.js', lineNumber: 5, column: 1, methodName: 'foo' }],
      codeFrame: null,
    });
  });

  test('invalid sourcemap JSON → 200 + fallback', async () => {
    const res = makeRes();
    await handleSymbolicateRequest(
      streamReq(JSON.stringify({ stack: [] })) as never,
      res as unknown as ServerResponse,
      new URL('http://x/symbolicate'),
      fixedRegistry(makeState('not a json sourcemap')),
      'ios',
      '/proj',
      undefined,
    );
    expect(res.statusCode).toBe(200);
    expect((res.payload as { stack: unknown[] }).stack).toEqual([]);
    expect((res.payload as { codeFrame: unknown }).codeFrame).toBeNull();
  });

  test('정상 sourcemap — frame 역매핑 후 200', async () => {
    const sourceMap = JSON.stringify({
      version: 3,
      sources: ['src/foo.ts'],
      names: ['bar'],
      mappings: 'AAAA',
    });
    const res = makeRes();
    await handleSymbolicateRequest(
      streamReq(
        JSON.stringify({
          stack: [{ file: 'bundle.js', lineNumber: 1, column: 0, methodName: null }],
        }),
      ) as never,
      res as unknown as ServerResponse,
      new URL('http://x/symbolicate?platform=ios'),
      fixedRegistry(makeState(sourceMap)),
      'ios',
      '/proj',
      undefined,
    );
    expect(res.statusCode).toBe(200);
    const stack = (res.payload as { stack: Array<{ file: string }> }).stack;
    expect(stack[0]?.file).toContain('foo.ts');
  });

  test('the code frame quotes sources of the bundle, not files that the client names', async () => {
    const dir = realpathSync(mkdtempSync(join(tmpdir(), 'zntc-rn-symbolicate-')));
    try {
      writeFileSync(join(dir, 'app.ts'), 'boom();\n');
      writeFileSync(join(dir, '.env'), 'SECRET=1\n');
      // Only the first line is mapped.
      const map = { version: 3, sources: ['app.ts'], names: [], mappings: 'AAAA' };
      const ask = async (...stack: object[]) => {
        const res = makeRes();
        await handleSymbolicateRequest(
          streamReq(JSON.stringify({ stack })) as never,
          res as unknown as ServerResponse,
          new URL('http://x/symbolicate'),
          fixedRegistry(makeState(JSON.stringify(map))),
          'ios',
          dir,
          undefined,
        );
        return (res.payload as { codeFrame: { fileName: string; content: string } | null })
          .codeFrame;
      };
      const secret = { file: join(dir, '.env'), lineNumber: 9, column: 0 };
      expect(await ask({ ...secret, lineNumber: 1, column: null }, secret)).toMatchObject({
        fileName: join(dir, 'app.ts'),
      });
      writeFileSync(join(dir, '.env'), Array(9).fill('SECRET=1').join('\n'));
      expect(await ask(secret)).toBeNull();
      const mapped = await ask(secret, { file: 'index.bundle', lineNumber: 1, column: 0 });
      expect(mapped).toMatchObject({
        fileName: join(dir, 'app.ts'),
        content: '> 1 | boom();\n    | ^\n  2 |',
      });
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test('a frame of an updated module is looked up in the map of its update', async () => {
    const dir = realpathSync(mkdtempSync(join(tmpdir(), 'zntc-rn-symbolicate-')));
    try {
      writeFileSync(join(dir, 'app.ts'), 'one();\ntwo();\n');
      const map = (source: string, mappings: string) =>
        JSON.stringify({ version: 3, sources: [source], names: [], mappings });
      const id = join(dir, 'app.ts');
      // Line 3 of the update is line 2 of the file. The bundle has other code there.
      const state = makeState(map('other.ts', 'AAAA;AACA;AACA'), { [id]: map(id, ';;AACA') });
      const ask = async (file: string) => {
        const res = makeRes();
        await handleSymbolicateRequest(
          streamReq(JSON.stringify({ stack: [{ file, lineNumber: 3, column: 0 }] })) as never,
          res as unknown as ServerResponse,
          new URL('http://x/symbolicate'),
          fixedRegistry(state),
          'ios',
          dir,
          undefined,
        );
        return res.payload as { stack: object[]; codeFrame: { content: string } | null };
      };
      for (const file of [`hmr-update:${id}`, id]) {
        const { stack, codeFrame } = await ask(file);
        expect(stack[0]).toMatchObject({ file: id, lineNumber: 2, column: 0 });
        expect(codeFrame?.content).toBe('  1 | one();\n> 2 | two();\n    | ^\n  3 |');
      }
      expect((await ask('http://x/index.bundle?platform=ios')).stack[0]).toMatchObject({
        file: join(dir, 'other.ts'),
        lineNumber: 3,
      });
      // The module is gone. Any answer from the map of the bundle would be wrong.
      const gone = `hmr-update:${join(dir, 'gone.ts')}`;
      expect((await ask(gone)).stack[0]).toMatchObject({ file: gone, lineNumber: 3 });
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test('customizeFrame collapse:true → 응답에 collapse 포함', async () => {
    const sourceMap = JSON.stringify({
      version: 3,
      sources: ['src/foo.ts'],
      names: [],
      mappings: 'AAAA',
    });
    const res = makeRes();
    await handleSymbolicateRequest(
      streamReq(
        JSON.stringify({
          stack: [{ file: 'bundle.js', lineNumber: 1, column: 0 }],
        }),
      ) as never,
      res as unknown as ServerResponse,
      new URL('http://x/symbolicate'),
      fixedRegistry(makeState(sourceMap)),
      'ios',
      '/proj',
      async () => ({ collapse: true }),
    );
    const stack = (res.payload as { stack: Array<{ collapse?: boolean }> }).stack;
    expect(stack[0]?.collapse).toBe(true);
  });

  test('platform query parsing — invalid → default', async () => {
    const recorded: string[] = [];
    const registry: PlatformStateRegistry = {
      platforms: new Map(),
      getOrCreate(p) {
        recorded.push(p);
        return makeState();
      },
      async stopAll() {},
    };
    await handleSymbolicateRequest(
      streamReq(JSON.stringify({ stack: [] })) as never,
      makeRes() as unknown as ServerResponse,
      new URL('http://x/symbolicate?platform=web'),
      registry,
      'android',
      '/proj',
      undefined,
    );
    expect(recorded).toEqual(['android']);
  });
});
