import { describe, expect, test } from 'bun:test';
import { Buffer } from 'node:buffer';
import { EventEmitter } from 'node:events';
import type { IncomingMessage } from 'node:http';
import type { Socket } from 'node:net';

import type { WatchHandle, WatchRebuildEvent } from '@zntc/core';

import { createHmrBridge } from './hmr-bridge.ts';
import type { PlatformState } from './platform-state.ts';

function fakeState(platform: 'ios' | 'android' = 'ios'): PlatformState {
  return {
    platform,
    outputDir: '/tmp',
    outputPath: '/tmp/b.js',
    handle: {
      stop() {},
      getBundleSourceMap: () => null,
      getHmrSourceMap: () => null,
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

interface RecordedMessage {
  type: string;
  [k: string]: unknown;
}

function recordMessages(adapter: ReturnType<typeof createHmrBridge>['adapter']): RecordedMessage[] {
  const recorded: RecordedMessage[] = [];
  const channel = adapter.channel as unknown as {
    broadcast: (msg: RecordedMessage) => void;
  };
  const orig = channel.broadcast.bind(channel);
  channel.broadcast = (msg) => {
    recorded.push(msg);
    orig(msg);
  };
  return recorded;
}

function rebuild(overrides: Partial<WatchRebuildEvent> = {}): WatchRebuildEvent {
  return {
    success: true,
    changed: [],
    updates: [],
    graphChanged: false,
    ...overrides,
  } as WatchRebuildEvent;
}

class MockSocket extends EventEmitter {
  written: Buffer[] = [];
  destroyed = false;
  write(chunk: Buffer | string): boolean {
    this.written.push(typeof chunk === 'string' ? Buffer.from(chunk) : Buffer.from(chunk));
    return true;
  }
  destroy(): void {
    this.destroyed = true;
  }
}

function fakeUpgradeRequest(): IncomingMessage {
  return {
    headers: { 'sec-websocket-key': 'dGhlIHNhbXBsZSBub25jZQ==' },
  } as unknown as IncomingMessage;
}

function clientTextFrame(text: string): Buffer {
  const payload = Buffer.from(text);
  const mask = Buffer.from([1, 2, 3, 4]);
  const header = Buffer.from([0x81, 0x80 | payload.length]);
  const masked = Buffer.allocUnsafe(payload.length);
  for (let i = 0; i < payload.length; i++) {
    masked[i] = payload[i]! ^ mask[i % 4]!;
  }
  return Buffer.concat([header, mask, masked]);
}

describe('createHmrBridge — onRebuild', () => {
  test('graphChanged=true → reload', () => {
    const bridge = createHmrBridge({ path: '/hot' });
    const recorded = recordMessages(bridge.adapter);
    bridge.callbacks.onRebuild!(fakeState(), rebuild({ graphChanged: true }));
    expect(recorded.map((m) => m.type)).toEqual(['hmr:reload']);
  });

  test('updates 있음 → start/update/done sequence + sourceMappingURL annotation', () => {
    const bridge = createHmrBridge({ path: '/hot' });
    const recorded = recordMessages(bridge.adapter);
    bridge.callbacks.onRebuild!(
      fakeState('android'),
      rebuild({
        updates: [{ id: 'src/foo.ts', code: "console.log('a');" }] as never,
      }),
    );
    expect(recorded.map((m) => m.type)).toEqual([
      'hmr:update-start',
      'hmr:update',
      'hmr:update-done',
    ]);
    const update = recorded[1] as { modules: Array<{ id: string; code: string }> };
    expect(update.modules[0]!.code).toContain(
      '//# sourceMappingURL=/__zntc_hmr_map/src%2Ffoo.ts?platform=android',
    );
  });

  test('updates 비어있고 graph 도 안 변함 → 메시지 0', () => {
    const bridge = createHmrBridge({ path: '/hot' });
    const recorded = recordMessages(bridge.adapter);
    bridge.callbacks.onRebuild!(fakeState(), rebuild());
    expect(recorded).toEqual([]);
  });

  test('success=false → error 메시지 (state.buildError 우선) + body wrapper', () => {
    const bridge = createHmrBridge({ path: '/hot' });
    const recorded = recordMessages(bridge.adapter);
    const state = fakeState();
    state.buildError = 'from state';
    bridge.callbacks.onRebuild!(state, rebuild({ success: false, error: 'from event' } as never));
    expect(recorded[0]).toEqual({
      type: 'hmr:error',
      message: 'from state',
      body: { type: 'BuildError', message: 'from state', errors: [{ description: 'from state' }] },
    });
  });

  test('undoing a mistake changes no code but tells the client that all is well', () => {
    const { adapter, callbacks } = createHmrBridge({ path: '/hot', silent: true });
    const recorded = recordMessages(adapter);
    const state = fakeState();
    const other = fakeState('android');
    const types = (event: WatchRebuildEvent, of = state) => {
      recorded.length = 0;
      callbacks.onRebuild?.(of, event);
      return recorded.map((message) => message.type);
    };
    const empty = ['hmr:update-start', 'hmr:update', 'hmr:update-done'];
    expect(types(rebuild({ success: false, error: 'bad' }))).toEqual(['hmr:error']);
    expect(types(rebuild(), other)).toEqual([]);
    expect(types(rebuild())).toEqual(empty);
    expect(recorded[1]).toMatchObject({ modules: [] });
    expect(types(rebuild())).toEqual([]);
    // A published build can have errors as well.
    const unresolved = rebuild({ errors: [{ text: 'Cannot resolve' }] } as never);
    expect(types(unresolved)).toEqual(['hmr:error']);
    expect(types(unresolved)).toEqual(['hmr:error']);
    expect(types(rebuild())).toEqual(empty);
    // A reload shows the repaired app by itself.
    types(rebuild({ success: false, error: 'bad' }));
    expect(types(rebuild({ graphChanged: true }))).toEqual(['hmr:reload']);
    expect(types(rebuild())).toEqual([]);
  });

  test('success=false + state.buildError null → event.error 사용', () => {
    const bridge = createHmrBridge({ path: '/hot' });
    const recorded = recordMessages(bridge.adapter);
    bridge.callbacks.onRebuild!(
      fakeState(),
      rebuild({ success: false, error: 'syntax bad' } as never),
    );
    expect(recorded[0]).toEqual({
      type: 'hmr:error',
      message: 'syntax bad',
      body: { type: 'BuildError', message: 'syntax bad', errors: [{ description: 'syntax bad' }] },
    });
  });

  test('a published build with errors still reports them, after the update', () => {
    const errors = [
      { file: '/app/a.ts', line: 2, column: 4, message: 'Cannot resolve module (./b)' },
      { file: '/app/c.ts', message: 'other' },
    ];
    const text = '/app/a.ts:2:5: Cannot resolve module (./b)\n/app/c.ts: other';
    for (const [change, sent] of [
      [
        { updates: [{ id: 'a', code: '1' }] },
        ['hmr:update-start', 'hmr:update', 'hmr:update-done'],
      ],
      [{ graphChanged: true }, ['hmr:reload']],
      [{}, []],
    ] as const) {
      const bridge = createHmrBridge({ path: '/hot', silent: true });
      const recorded = recordMessages(bridge.adapter);
      bridge.callbacks.onRebuild!(fakeState(), rebuild({ ...change, errors } as never));
      expect(recorded.map((m) => m.type)).toEqual([...sent, 'hmr:error']);
      expect(recorded.at(-1)).toMatchObject({
        message: text,
        body: { errors: [{ filename: '/app/a.ts', lineNumber: 2, column: 5 }] },
      });
    }
  });

  test('success=false 에서 둘 다 null → fallback 메시지', () => {
    const bridge = createHmrBridge({ path: '/hot' });
    const recorded = recordMessages(bridge.adapter);
    bridge.callbacks.onRebuild!(fakeState(), rebuild({ success: false } as never));
    expect(recorded[0]).toEqual({
      type: 'hmr:error',
      message: 'Unknown build error',
      body: {
        type: 'BuildError',
        message: 'Unknown build error',
        errors: [{ description: 'Unknown build error' }],
      },
    });
  });
});

describe('createHmrBridge — acceptUpgrade', () => {
  test('acceptUpgrade 호출 → channel.accept + initial greeting', () => {
    const bridge = createHmrBridge({ path: '/hot' });
    let acceptCalled = 0;
    let greetingCalled = 0;
    const adapter = bridge.adapter as unknown as {
      channel: { accept: (req: unknown, sock: unknown) => void };
      sendInitialGreeting: () => void;
    };
    adapter.channel.accept = () => {
      acceptCalled++;
    };
    adapter.sendInitialGreeting = () => {
      greetingCalled++;
    };
    bridge.acceptUpgrade({} as never, {} as never);
    expect(acceptCalled).toBe(1);
    expect(greetingCalled).toBe(1);
  });

  test('path readonly 노출', () => {
    const bridge = createHmrBridge({ path: '/__zntc_hot__' });
    expect(bridge.path).toBe('/__zntc_hot__');
  });
});

describe('createHmrBridge — client log forwarding', () => {
  test('forwardClientLogs 기본값 true — Metro 처럼 incoming log 를 터미널에 출력', () => {
    const bridge = createHmrBridge({ path: '/hot' });
    const socket = new MockSocket();
    const original = console.log;
    const calls: unknown[][] = [];
    console.log = (...args: unknown[]) => {
      calls.push(args);
    };
    try {
      bridge.acceptUpgrade(fakeUpgradeRequest(), socket as unknown as Socket);
      socket.emit(
        'data',
        clientTextFrame(JSON.stringify({ type: 'log', level: 'error', data: ['boom'] })),
      );
    } finally {
      console.log = original;
    }
    expect(calls).toHaveLength(1);
    expect(String(calls[0]![0])).toContain('ERROR');
    expect(String(calls[0]![0])).toContain('boom');
  });

  test('forwardClientLogs=false — incoming log 를 터미널에 출력하지 않음', () => {
    const bridge = createHmrBridge({ path: '/hot', forwardClientLogs: false });
    const socket = new MockSocket();
    const original = console.log;
    const calls: unknown[][] = [];
    console.log = (...args: unknown[]) => {
      calls.push(args);
    };
    try {
      bridge.acceptUpgrade(fakeUpgradeRequest(), socket as unknown as Socket);
      socket.emit(
        'data',
        clientTextFrame(JSON.stringify({ type: 'log', level: 'error', data: ['boom'] })),
      );
    } finally {
      console.log = original;
    }
    expect(calls).toEqual([]);
  });

  test('forwardClientLogs=true — incoming log 를 터미널에 출력', () => {
    const bridge = createHmrBridge({ path: '/hot', forwardClientLogs: true });
    const socket = new MockSocket();
    const original = console.log;
    const calls: unknown[][] = [];
    console.log = (...args: unknown[]) => {
      calls.push(args);
    };
    try {
      bridge.acceptUpgrade(fakeUpgradeRequest(), socket as unknown as Socket);
      socket.emit(
        'data',
        clientTextFrame(JSON.stringify({ type: 'log', level: 'error', data: ['boom'] })),
      );
    } finally {
      console.log = original;
    }
    expect(calls).toHaveLength(1);
    expect(String(calls[0]![0])).toContain('ERROR');
    expect(String(calls[0]![0])).toContain('boom');
  });
});
