import { afterEach, beforeEach, describe, expect, jest, mock, test } from 'bun:test';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname_ = dirname(fileURLToPath(import.meta.url));
const HMR_CLIENT_PATH = join(__dirname_, '..', '..', 'runtime', 'zntc-hmr-client.cjs');
const HMR_CLIENT_SOURCE = readFileSync(HMR_CLIENT_PATH, 'utf-8');

// 배너는 적어도 이만큼 보인 뒤에 사라진다 (클라이언트의 `_hideRefreshing`).
const MIN_SHOW_MS = 300;

// CommonJS 식 module.exports 패턴 — 평가 후 module.exports 회수.
function loadHmrClient(globalEnv) {
  const moduleObj = { exports: {} };
  const fnSource = `
    var module = arguments[0];
    var global = arguments[1];
    var WebSocket = arguments[2];
    var console = arguments[3];
    var __zntc_apply_update = arguments[4];
    var __zntc_reload = arguments[5];
    var location = arguments[6];
    var window = arguments[7];
    var __ZNTC_FORWARD_CLIENT_LOGS__ = arguments[8];
    var require = arguments[9];
    ${HMR_CLIENT_SOURCE}
    return module.exports;
  `;
  const factory = new Function(fnSource);
  return factory(
    moduleObj,
    globalEnv.global,
    globalEnv.WebSocket,
    globalEnv.console,
    globalEnv.__zntc_apply_update,
    globalEnv.__zntc_reload,
    globalEnv.location,
    globalEnv.window,
    globalEnv.forwardClientLogs,
    globalEnv.require,
  );
}

class MockWebSocket {
  constructor(url) {
    MockWebSocket.lastUrl = url;
    MockWebSocket.instances.push(this);
    this.readyState = 1;
    this.url = url;
    this.sent = [];
    this.onopen = null;
    this.onmessage = null;
    this.onerror = null;
    this.onclose = null;
  }
  send(data) {
    this.sent.push(data);
  }
  close() {
    this.readyState = 3;
    if (this.onclose) this.onclose();
  }
  static reset() {
    MockWebSocket.instances = [];
    MockWebSocket.lastUrl = null;
  }
}
MockWebSocket.instances = [];

// React Native 의 모듈들. 없는 이름은 실제처럼 require 가 실패한다.
let modules;
function requireModule(specifier) {
  if (specifier in modules) return modules[specifier];
  throw new Error(`Unexpected require: ${specifier}`);
}

let HMRClient;
let mockGlobal;
let mockConsole;
let mockDevLoadingView;
let mockPrettyFormat;
let originalConsole;

beforeEach(() => {
  jest.useFakeTimers();
  MockWebSocket.reset();
  mockDevLoadingView = {
    showMessage: mock(() => {}),
    hide: mock(() => {}),
  };
  mockGlobal = {
    WebSocket: MockWebSocket,
    __zntc_apply_update: mock(() => {}),
    __zntc_reload: mock(() => {}),
  };
  mockConsole = {
    log: mock(() => {}),
    info: mock(() => {}),
    warn: mock(() => {}),
    error: mock(() => {}),
    debug: mock(() => {}),
  };
  // As the package itself: `default` is the function, not another object with `format`.
  const format = mock((item) => `formatted:${item && item.message ? item.message : String(item)}`);
  mockPrettyFormat = { default: format, format, plugins: { ReactElement: {} } };
  originalConsole = { ...mockConsole };
  modules = {
    'pretty-format': mockPrettyFormat,
    './DevLoadingView': { default: mockDevLoadingView },
    './Platform': { default: { OS: 'ios' } },
    '../LogBox/LogBox': { default: { clearAllLogs: mock(() => {}) } },
    '../NativeModules/specs/NativeRedBox': { default: { dismiss: mock(() => {}) } },
    '../Core/NativeExceptionsManager': { default: { dismissRedbox: mock(() => {}) } },
  };
  HMRClient = loadHmrClient({
    global: mockGlobal,
    WebSocket: MockWebSocket,
    console: mockConsole,
    __zntc_apply_update: mockGlobal.__zntc_apply_update,
    __zntc_reload: mockGlobal.__zntc_reload,
    location: { reload: mock(() => {}) },
    window: undefined,
    forwardClientLogs: true,
    require: requireModule,
  });
});

afterEach(() => {
  jest.useRealTimers();
  MockWebSocket.reset();
});

describe('module.exports — Metro 호환', () => {
  test('default export 가 module.exports 와 같은 객체 (setUpBatchedBridge 호환)', () => {
    expect(HMRClient.default).toBe(HMRClient);
  });

  test('Metro HMRClient interface 의 method 모두 존재', () => {
    expect(typeof HMRClient.setup).toBe('function');
    expect(typeof HMRClient.enable).toBe('function');
    expect(typeof HMRClient.disable).toBe('function');
    expect(typeof HMRClient.registerBundle).toBe('function');
    expect(typeof HMRClient.log).toBe('function');
  });
});

describe('setup()', () => {
  test('WebSocket URL 형성 (`wss://` for https scheme)', () => {
    HMRClient.setup('ios', '/abs/index.js', 'localhost', 8081, true, 'https');
    expect(MockWebSocket.lastUrl).toBe('wss://localhost:8081/hot?bundler=zntc');
  });

  test('WebSocket URL 형성 (`ws://` for non-https)', () => {
    HMRClient.setup('ios', '/abs/index.js', '127.0.0.1', 8081, true, 'http');
    expect(MockWebSocket.lastUrl).toBe('ws://127.0.0.1:8081/hot?bundler=zntc');
  });

  test('port 미지정 시 portPart 생략', () => {
    HMRClient.setup('android', '/abs/index.js', 'localhost', null, true, 'http');
    expect(MockWebSocket.lastUrl).toBe('ws://localhost/hot?bundler=zntc');
  });

  test('port 빈 string 시 portPart 생략', () => {
    HMRClient.setup('android', '/abs/index.js', 'localhost', '', true, 'http');
    expect(MockWebSocket.lastUrl).toBe('ws://localhost/hot?bundler=zntc');
  });

  test('두 번째 setup 호출은 no-op (idempotent)', () => {
    HMRClient.setup('ios', '/abs/idx.js', 'localhost', 8081, true, 'http');
    HMRClient.setup('android', '/abs/idx.js', 'localhost', 9000, true, 'http');
    expect(MockWebSocket.instances.length).toBe(1);
  });

  test('isEnabled=false 시 _enabled false', () => {
    HMRClient.setup('ios', '/abs/idx.js', 'localhost', 8081, false, 'http');
    expect(HMRClient._enabled).toBe(false);
  });
});

describe('onopen — hmr:connected + Metro log path', () => {
  test("'hmr:connected' 메시지 송출 + bundleEntry/platform 포함", () => {
    HMRClient.setup('ios', '/abs/idx.js', 'localhost', 8081, true, 'http');
    const ws = MockWebSocket.instances[0];
    ws.onopen();
    const msg = JSON.parse(ws.sent[0]);
    expect(msg).toEqual({ type: 'hmr:connected', bundleEntry: '/abs/idx.js', platform: 'ios' });
  });

  test('setup 은 console 을 직접 wrap 하지 않고 HMRClient.log 만 forward', () => {
    HMRClient.setup('ios', '/abs/idx.js', 'localhost', 8081, true, 'http');
    const ws = MockWebSocket.instances[0];
    ws.onopen();
    mockConsole.log('hello');
    expect(originalConsole.log).toHaveBeenCalledWith('hello');
    expect(ws.sent.length).toBe(1);

    HMRClient.log('log', ['hello']);
    expect(ws.sent.length).toBe(2);
    const log = JSON.parse(ws.sent[1]);
    expect(log.type).toBe('log');
    expect(log.level).toBe('log');
    expect(log.data).toEqual(['hello']);
  });

  test('nativeModuleProxy.DevLoadingView 가 있으면 호출 시점 native module 을 직접 사용', () => {
    const nativeDevLoadingView = {
      showMessage: mock(() => {}),
      hide: mock(() => {}),
    };
    HMRClient = loadHmrClient({
      global: {
        ...mockGlobal,
        nativeModuleProxy: { DevLoadingView: nativeDevLoadingView },
      },
      WebSocket: MockWebSocket,
      console: mockConsole,
      __zntc_apply_update: mockGlobal.__zntc_apply_update,
      __zntc_reload: mockGlobal.__zntc_reload,
      location: { reload: mock(() => {}) },
      window: undefined,
      forwardClientLogs: true,
      require: (specifier) => {
        if (specifier === 'pretty-format') return mockPrettyFormat;
        if (specifier === './DevLoadingView') return { default: mockDevLoadingView };
        throw new Error(`Unexpected require: ${specifier}`);
      },
    });
    HMRClient.setup('ios', '/abs/idx.js', 'localhost', 8081, true, 'http');
    const ws = MockWebSocket.instances[0];
    ws.onopen();

    ws.onmessage({ data: JSON.stringify({ type: 'hmr:update-start' }) });
    ws.onmessage({ data: JSON.stringify({ type: 'hmr:update-done' }) });

    // The native method takes three arguments and unsigned colors.
    expect(nativeDevLoadingView.showMessage).toHaveBeenCalledWith(
      'Refreshing...',
      0xffffffff,
      0xff2584e8,
    );
    jest.advanceTimersByTime(MIN_SHOW_MS);
    expect(nativeDevLoadingView.hide).toHaveBeenCalled();
    expect(mockDevLoadingView.showMessage).not.toHaveBeenCalled();
  });

  test('forwardClientLogs=false 여도 client console wrap 은 설치하지 않음', () => {
    HMRClient = loadHmrClient({
      global: mockGlobal,
      WebSocket: MockWebSocket,
      console: mockConsole,
      __zntc_apply_update: mockGlobal.__zntc_apply_update,
      __zntc_reload: mockGlobal.__zntc_reload,
      location: { reload: mock(() => {}) },
      window: undefined,
      forwardClientLogs: false,
      require: (specifier) => {
        if (specifier === 'pretty-format') return mockPrettyFormat;
        if (specifier === './DevLoadingView') return { default: mockDevLoadingView };
        throw new Error(`Unexpected require: ${specifier}`);
      },
    });
    HMRClient.setup('ios', '/abs/idx.js', 'localhost', 8081, true, 'http');
    const ws = MockWebSocket.instances[0];
    ws.onopen();
    mockConsole.log('hello');
    expect(originalConsole.log).toHaveBeenCalledWith('hello');
    expect(ws.sent.length).toBe(1);
  });

  test('non-string log item 은 Metro 처럼 pretty-format 으로 format', () => {
    HMRClient.setup('ios', '/abs/idx.js', 'localhost', 8081, true, 'http');
    const ws = MockWebSocket.instances[0];
    ws.onopen();
    HMRClient.log('error', [new Error('boom')]);
    const log = JSON.parse(ws.sent[1]);
    expect(mockPrettyFormat.format).toHaveBeenCalledWith(expect.any(Error), {
      escapeString: true,
      highlight: true,
      maxDepth: 3,
      min: true,
      plugins: [mockPrettyFormat.plugins.ReactElement],
    });
    expect(log.data).toEqual(['formatted:boom']);
  });

  test('pretty-format 실패 시 Metro 처럼 log frame 을 보내지 않음', () => {
    HMRClient = loadHmrClient({
      global: mockGlobal,
      WebSocket: MockWebSocket,
      console: mockConsole,
      __zntc_apply_update: mockGlobal.__zntc_apply_update,
      __zntc_reload: mockGlobal.__zntc_reload,
      location: { reload: mock(() => {}) },
      window: undefined,
      forwardClientLogs: true,
      require: (specifier) => {
        if (specifier === 'pretty-format') {
          return {
            format: mock(() => {
              throw new Error('format failed');
            }),
            plugins: { ReactElement: {} },
          };
        }
        if (specifier === './DevLoadingView') return { default: mockDevLoadingView };
        throw new Error(`Unexpected require: ${specifier}`);
      },
    });
    HMRClient.setup('ios', '/abs/idx.js', 'localhost', 8081, true, 'http');
    const ws = MockWebSocket.instances[0];
    ws.onopen();
    expect(() => HMRClient.log('log', [{ a: 1 }])).not.toThrow();
    expect(ws.sent).toHaveLength(1);
  });

  test('source 에 JSON.parse(JSON.stringify 패턴 없음 (#2885 deep-clone 회귀 가드)', () => {
    expect(HMR_CLIENT_SOURCE).not.toContain('JSON.parse(JSON.stringify');
  });

  test('wrap 함수가 JSON.parse 호출 안 함 (deep-clone 부재 직접 검증) (#2885)', () => {
    HMRClient.setup('ios', '/abs/idx.js', 'localhost', 8081, true, 'http');
    const ws = MockWebSocket.instances[0];
    ws.onopen();
    const originalParse = JSON.parse;
    let parseCalls = 0;
    JSON.parse = function () {
      parseCalls++;
      return originalParse.apply(JSON, arguments);
    };
    try {
      HMRClient.log('log', [{ a: 1, b: { c: 2 } }]);
    } finally {
      JSON.parse = originalParse;
    }
    expect(parseCalls).toBe(0);
  });

  test('bufferedAmount 1MB 초과 시 send drop (#2885 burst 누적 가드)', () => {
    HMRClient.setup('ios', '/abs/idx.js', 'localhost', 8081, true, 'http');
    const ws = MockWebSocket.instances[0];
    ws.onopen();
    const sentBefore = ws.sent.length;
    ws.bufferedAmount = 2 * 1024 * 1024;
    HMRClient.log('log', ['this should be dropped']);
    expect(ws.sent.length).toBe(sentBefore);
    ws.bufferedAmount = 0;
    HMRClient.log('log', ['this should pass']);
    expect(ws.sent.length).toBe(sentBefore + 1);
  });

  test('readyState !== OPEN 시 send drop (#2885 stale connection 가드)', () => {
    HMRClient.setup('ios', '/abs/idx.js', 'localhost', 8081, true, 'http');
    const ws = MockWebSocket.instances[0];
    ws.onopen();
    const sentBefore = ws.sent.length;
    ws.readyState = 0; // CONNECTING
    HMRClient.log('log', ['not yet open']);
    expect(ws.sent.length).toBe(sentBefore);
    ws.readyState = 2; // CLOSING
    HMRClient.log('log', ['closing']);
    expect(ws.sent.length).toBe(sentBefore);
    ws.readyState = 3; // CLOSED
    HMRClient.log('log', ['closed']);
    expect(ws.sent.length).toBe(sentBefore);
  });
});

describe('onmessage — Metro 메시지 분기', () => {
  function setupConnected() {
    HMRClient.setup('ios', '/abs/idx.js', 'localhost', 8081, true, 'http');
    const ws = MockWebSocket.instances[0];
    ws.onopen();
    return ws;
  }

  test('hmr:update-start (isInitial=true) — DevLoadingView.showMessage 호출 안 함', () => {
    const ws = setupConnected();
    ws.onmessage({ data: JSON.stringify({ type: 'hmr:update-start', isInitialUpdate: true }) });
    expect(mockDevLoadingView.showMessage).not.toHaveBeenCalled();
  });

  test("hmr:update-start (incremental) — DevLoadingView.showMessage('Refreshing...', 'refresh')", () => {
    const ws = setupConnected();
    ws.onmessage({ data: JSON.stringify({ type: 'hmr:update-start' }) });
    expect(mockDevLoadingView.showMessage).toHaveBeenCalledWith('Refreshing...', 'refresh');
  });

  test('hmr:update — __zntc_apply_update 호출 with modules', () => {
    const ws = setupConnected();
    const modules = [{ id: 'abc', code: '__d(...)' }];
    ws.onmessage({ data: JSON.stringify({ type: 'hmr:update', modules }) });
    expect(mockGlobal.__zntc_apply_update).toHaveBeenCalledWith(modules);
  });

  test('hmr:update — modules 없으면 __zntc_apply_update 호출 안 함', () => {
    const ws = setupConnected();
    ws.onmessage({ data: JSON.stringify({ type: 'hmr:update' }) });
    expect(mockGlobal.__zntc_apply_update).not.toHaveBeenCalled();
  });

  test('hmr:update-done — pendingUpdates 0 도달 시 DevLoadingView.hide', () => {
    const ws = setupConnected();
    ws.onmessage({ data: JSON.stringify({ type: 'hmr:update-start' }) });
    ws.onmessage({ data: JSON.stringify({ type: 'hmr:update-done' }) });
    expect(mockDevLoadingView.hide).not.toHaveBeenCalled();
    jest.advanceTimersByTime(MIN_SHOW_MS);
    expect(mockDevLoadingView.hide).toHaveBeenCalled();
  });

  test('hmr:update-done 중첩 — 마지막 update-done 에서만 hide', () => {
    const ws = setupConnected();
    ws.onmessage({ data: JSON.stringify({ type: 'hmr:update-start' }) });
    ws.onmessage({ data: JSON.stringify({ type: 'hmr:update-start' }) });
    ws.onmessage({ data: JSON.stringify({ type: 'hmr:update-done' }) });
    jest.advanceTimersByTime(MIN_SHOW_MS);
    expect(mockDevLoadingView.hide).not.toHaveBeenCalled();
    ws.onmessage({ data: JSON.stringify({ type: 'hmr:update-done' }) });
    jest.advanceTimersByTime(MIN_SHOW_MS);
    expect(mockDevLoadingView.hide).toHaveBeenCalledTimes(1);
  });

  test('hmr:reload — __zntc_reload 호출', () => {
    const ws = setupConnected();
    ws.onmessage({ data: JSON.stringify({ type: 'hmr:reload' }) });
    expect(mockGlobal.__zntc_reload).toHaveBeenCalled();
  });

  test('hmr:reload — __zntc_reload 없으면 location.reload fallback', () => {
    const reload = mock(() => {});
    HMRClient = loadHmrClient({
      global: mockGlobal,
      WebSocket: MockWebSocket,
      console: mockConsole,
      __zntc_apply_update: mockGlobal.__zntc_apply_update,
      __zntc_reload: undefined,
      location: { reload },
      window: undefined,
      forwardClientLogs: true,
      require: (specifier) => {
        if (specifier === 'pretty-format') return mockPrettyFormat;
        if (specifier === './DevLoadingView') return { default: mockDevLoadingView };
        throw new Error(`Unexpected require: ${specifier}`);
      },
    });
    const ws = setupConnected();

    ws.onmessage({ data: JSON.stringify({ type: 'hmr:reload' }) });

    expect(reload).toHaveBeenCalled();
  });

  // LogBox 는 던져진 오류의 문구로 문법 오류 화면을 고른다.
  function thrownBy(run) {
    try {
      run();
    } catch (error) {
      return error;
    }
    return null;
  }

  test('hmr:error — 문법 오류 화면이 뜨도록 오류를 던진다', () => {
    const ws = setupConnected();
    const text = 'SyntaxError: /proj/src/App.tsx: Expression expected (42:7)\n\n> 42 | <<';
    const error = thrownBy(() =>
      ws.onmessage({
        data: JSON.stringify({ type: 'hmr:error', message: 'plain', body: { message: text } }),
      }),
    );
    expect(error.message).toBe(`TransformError ${text}`);
    expect(error.preventSymbolication).toBe(true);
    expect(modules['../NativeModules/specs/NativeRedBox'].default.dismiss).toHaveBeenCalled();
    expect(originalConsole.error).not.toHaveBeenCalled();
    expect(originalConsole.warn).not.toHaveBeenCalled();
  });

  test('hmr:error — body 가 없으면 message 를 쓴다', () => {
    const ws = setupConnected();
    const error = thrownBy(() =>
      ws.onmessage({ data: JSON.stringify({ type: 'hmr:error', message: 'boom' }) }),
    );
    expect(error.message).toBe('TransformError boom');
  });

  test('hmr:update — 코드가 바뀌지 않아도 떠 있는 오류를 먼저 닫는다', () => {
    const ws = setupConnected();
    const { clearAllLogs } = modules['../LogBox/LogBox'].default;
    ws.onmessage({ data: JSON.stringify({ type: 'hmr:update', modules: [] }) });
    expect(clearAllLogs).toHaveBeenCalledTimes(1);
    expect(modules['../NativeModules/specs/NativeRedBox'].default.dismiss).toHaveBeenCalled();
    expect(mockGlobal.__zntc_apply_update).not.toHaveBeenCalled();
    mockGlobal.__zntc_apply_update.mockImplementation(() => {
      expect(clearAllLogs).toHaveBeenCalledTimes(2);
    });
    ws.onmessage({ data: JSON.stringify({ type: 'hmr:update', modules: [{ id: 'a' }] }) });
    expect(mockGlobal.__zntc_apply_update).toHaveBeenCalled();
    expect(originalConsole.error).not.toHaveBeenCalled();
  });

  test('Android 는 NativeExceptionsManager 로 오류 화면을 닫는다', () => {
    modules['./Platform'].default.OS = 'android';
    const ws = setupConnected();
    ws.onmessage({ data: JSON.stringify({ type: 'hmr:update', modules: [] }) });
    expect(modules['../Core/NativeExceptionsManager'].default.dismissRedbox).toHaveBeenCalled();
  });

  test('Fast Refresh 를 끈 동안 온 update 는 켤 때 한 번에 적용한다', () => {
    const ws = setupConnected();
    HMRClient.disable();
    const send = (...sent) =>
      ws.onmessage({ data: JSON.stringify({ type: 'hmr:update', modules: sent }) });
    ws.onmessage({ data: JSON.stringify({ type: 'hmr:update-start' }) });
    send({ id: 'a', code: 'a1' }, { id: 'b', code: 'b1' });
    send({ id: 'a', code: 'a2' });
    ws.onmessage({ data: JSON.stringify({ type: 'hmr:update-done' }) });
    expect(mockDevLoadingView.showMessage).not.toHaveBeenCalled();
    expect(mockGlobal.__zntc_apply_update).not.toHaveBeenCalled();
    HMRClient.enable();
    expect(mockGlobal.__zntc_apply_update).toHaveBeenCalledTimes(1);
    expect(mockGlobal.__zntc_apply_update).toHaveBeenCalledWith([
      { id: 'b', code: 'b1' },
      { id: 'a', code: 'a2' },
    ]);
    HMRClient.disable();
    HMRClient.enable();
    expect(mockGlobal.__zntc_apply_update).toHaveBeenCalledTimes(1);
  });

  test('Fast Refresh 를 끈 동안의 오류와 reload 는 켤 때 나타난다', () => {
    const ws = setupConnected();
    const failed = { data: JSON.stringify({ type: 'hmr:error', message: 'boom' }) };
    HMRClient.disable();
    ws.onmessage(failed);
    expect(thrownBy(() => HMRClient.enable()).message).toBe('TransformError boom');
    expect(thrownBy(() => HMRClient.enable())).toBeNull();
    // 그 사이에 고쳤으면 보일 것이 없다.
    HMRClient.disable();
    ws.onmessage(failed);
    ws.onmessage({ data: JSON.stringify({ type: 'hmr:update-start' }) });
    expect(thrownBy(() => HMRClient.enable())).toBeNull();
    HMRClient.disable();
    ws.onmessage({ data: JSON.stringify({ type: 'hmr:reload' }) });
    expect(mockGlobal.__zntc_reload).not.toHaveBeenCalled();
    HMRClient.enable();
    expect(mockGlobal.__zntc_reload).toHaveBeenCalledTimes(1);
  });

  test('invalid JSON — console.warn', () => {
    const ws = setupConnected();
    ws.onmessage({ data: 'not-json{' });
    expect(originalConsole.warn).toHaveBeenCalled();
  });
});

describe('onerror / onclose / log()', () => {
  test('서버가 없던 앱에는 연결 실패를 알리지 않는다', () => {
    HMRClient.setup('ios', '/abs/idx.js', 'localhost', 8081, true, 'http');
    const ws = MockWebSocket.instances[0];
    ws.onerror({ message: 'refused' });
    ws.onclose({ code: 1006 });
    expect(mockConsole.warn).not.toHaveBeenCalled();
    expect(mockDevLoadingView.showMessage).not.toHaveBeenCalled();
    // 직접 켜려는 사람은 이유를 본다.
    expect(() => HMRClient.enable()).toThrow('Cannot connect to the ZNTC dev server.');
    expect(() => HMRClient.enable()).toThrow('refused');
  });

  test('연결된 서버가 사라지면 한 번 알린다', () => {
    HMRClient.setup('ios', '/abs/idx.js', 'localhost', 8081, true, 'http');
    const ws = MockWebSocket.instances[0];
    ws.onopen();
    ws.onmessage({ data: JSON.stringify({ type: 'hmr:update-start', isInitialUpdate: true }) });
    ws.onerror({ message: 'reset' });
    ws.onclose({ code: 1006, reason: 'reset' });
    expect(mockDevLoadingView.showMessage).toHaveBeenCalledTimes(1);
    expect(mockDevLoadingView.showMessage).toHaveBeenCalledWith(
      'Fast Refresh disconnected. Reload app to reconnect.',
      'error',
      { dismissButton: true },
    );
    expect(mockConsole.warn).toHaveBeenCalledTimes(1);
    expect(mockConsole.warn.mock.calls[0][0]).toContain('Disconnected from the ZNTC dev server');
  });

  test('조금 전 update 의 배너 정리가 끊김 안내를 닫지 않는다', () => {
    HMRClient.setup('ios', '/abs/idx.js', 'localhost', 8081, true, 'http');
    const ws = MockWebSocket.instances[0];
    ws.onmessage({ data: JSON.stringify({ type: 'hmr:update-start' }) });
    ws.onmessage({ data: JSON.stringify({ type: 'hmr:update-done' }) });
    ws.onclose({ code: 1006 });
    expect(mockDevLoadingView.showMessage).toHaveBeenLastCalledWith(
      'Fast Refresh disconnected. Reload app to reconnect.',
      'error',
      { dismissButton: true },
    );
    mockDevLoadingView.hide.mockClear();
    jest.advanceTimersByTime(MIN_SHOW_MS);
    expect(mockDevLoadingView.hide).not.toHaveBeenCalled();
  });

  test('앱에 들어 있는 번들은 서버에 연결하지 않는다', () => {
    modules['../Core/Devtools/getDevServer'] = {
      default: () => ({ bundleLoadedFromServer: false }),
    };
    HMRClient.setup('ios', '/abs/idx.js', 'localhost', 8081, true, 'http');
    expect(MockWebSocket.instances).toHaveLength(0);
    expect(mockConsole.warn).not.toHaveBeenCalled();
  });

  test('배너는 React Native 의 것을 먼저 쓰고, 직접 부를 때는 인자 개수를 맞춘다', () => {
    const calls = [];
    // 새 React Native 의 native 메서드는 인자 네 개를 선언한다.
    const native = {
      showMessage: (message, color, background, dismissButton) =>
        calls.push([message, color, background, dismissButton]),
      hide: () => {},
    };
    mockGlobal.nativeModuleProxy = { DevLoadingView: native };
    modules['./NativeDevLoadingView'] = { default: native };
    HMRClient.setup('ios', '/abs/idx.js', 'localhost', 8081, true, 'http');
    const ws = MockWebSocket.instances[0];
    ws.onmessage({ data: JSON.stringify({ type: 'hmr:update-start' }) });
    expect(mockDevLoadingView.showMessage).toHaveBeenCalledWith('Refreshing...', 'refresh');
    expect(calls).toEqual([]);
    modules['./NativeDevLoadingView'] = { default: null };
    HMRClient._devLoadingView = null;
    ws.onclose({ code: 1006 });
    expect(calls).toEqual([
      ['Fast Refresh disconnected. Reload app to reconnect.', 0xffffffff, 0xff2584e8, true],
    ]);
  });

  test('onclose — _socket null 로 reset', () => {
    HMRClient.setup('ios', '/abs/idx.js', 'localhost', 8081, true, 'http');
    const ws = MockWebSocket.instances[0];
    ws.onclose();
    expect(HMRClient._socket).toBeNull();
  });

  test('log() — readyState 1 일 때만 send', () => {
    HMRClient.setup('ios', '/abs/idx.js', 'localhost', 8081, true, 'http');
    const ws = MockWebSocket.instances[0];
    HMRClient.log('warn', ['hello']);
    const msg = JSON.parse(ws.sent[0]);
    expect(msg).toEqual({ type: 'log', level: 'warn', data: ['hello'] });
  });

  test('log() — _socket null 시 no-op', () => {
    HMRClient.log('warn', ['x']);
    // 예외 없이 통과
    expect(true).toBe(true);
  });
});

describe('registerBundle() / enable()', () => {
  test('registerBundle — no-op (ZNTC bundler 는 등록 불필요)', () => {
    expect(() => HMRClient.registerBundle('any-url')).not.toThrow();
  });

  test('enable() 후 disable() 후 enable() 토글', () => {
    HMRClient.enable();
    expect(HMRClient._enabled).toBe(true);
    HMRClient.disable();
    expect(HMRClient._enabled).toBe(false);
    HMRClient.enable();
    expect(HMRClient._enabled).toBe(true);
  });
});
