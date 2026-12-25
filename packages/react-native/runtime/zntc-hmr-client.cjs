/**
 * ZNTC HMR Client - Metro HMRClient interface replacement for ZNTC bundler.
 * Connects to the dev server WebSocket and applies ZNTC-format HMR updates
 * via __zntc_apply_update() (injected by ZNTC dev mode runtime).
 */
'use strict';

// JSI 는 색상을 uint32 로 기대 — 음수(-1)는 HostFunction throw 위험. unsigned hex 사용.
var REFRESH_TEXT_COLOR = 0xffffffff; // #ffffff
var REFRESH_BACKGROUND_COLOR = 0xff2584e8; // #2584e8
var BUFFER_LIMIT = 1024 * 1024;
var prettyFormat = require('pretty-format');
var prettyFormatImpl = prettyFormat && (prettyFormat.default || prettyFormat);

function getRoot() {
  return (
    (typeof global !== 'undefined' && global) ||
    (typeof globalThis !== 'undefined' && globalThis) ||
    (typeof window !== 'undefined' && window) ||
    null
  );
}

function getDirectNativeDevLoadingView() {
  try {
    var root = getRoot();
    if (root) {
      if (root.nativeModuleProxy && root.nativeModuleProxy.DevLoadingView) {
        return root.nativeModuleProxy.DevLoadingView;
      }
      if (typeof root.__turboModuleProxy === 'function') {
        var turboModule = root.__turboModuleProxy('DevLoadingView');
        if (turboModule) return turboModule;
      }
      if (root.NativeModules && root.NativeModules.DevLoadingView) {
        return root.NativeModules.DevLoadingView;
      }
    }
  } catch {
    // fallback 으로 내려간다.
  }

  try {
    if (typeof require === 'function') {
      var nativeModules = require('../BatchedBridge/NativeModules');
      nativeModules = nativeModules && (nativeModules.default || nativeModules);
      if (nativeModules && nativeModules.DevLoadingView) {
        return nativeModules.DevLoadingView;
      }
    }
  } catch {
    // fallback 으로 내려간다.
  }

  try {
    if (typeof require === 'function') {
      var rn = require('react-native');
      var rnNativeModules = rn && rn.NativeModules;
      if (rnNativeModules && rnNativeModules.DevLoadingView) {
        return rnNativeModules.DevLoadingView;
      }
    }
  } catch {
    // fallback 으로 내려간다.
  }

  return null;
}

function wrapNativeDevLoadingView(nativeDevLoadingView) {
  return {
    showMessage: function (message, _type, options) {
      // 인자 개수가 native 선언과 다르면 JSI HostFunction 이 throw → 배너 미표시.
      // 새 React Native 는 닫기 버튼 여부를 네 번째 인자로 받는다.
      var args = [message, REFRESH_TEXT_COLOR, REFRESH_BACKGROUND_COLOR];
      if (nativeDevLoadingView.showMessage.length > 3) {
        args.push(!!(options && options.dismissButton));
      }
      nativeDevLoadingView.showMessage.apply(nativeDevLoadingView, args);
    },
    hide: function () {
      nativeDevLoadingView.hide();
    },
  };
}

// React Native 의 wrapper 는 자기 버전에 맞는 인자를 넘긴다. 다만 그 안의 native module 이
// 초기화 시점에 null 로 굳을 수 있어, 그때는 호출 시점에 직접 다시 찾는다.
function getDevLoadingView() {
  try {
    var spec = require('./NativeDevLoadingView');
    if (spec && spec.default) return require('./DevLoadingView').default;
  } catch {
    // fallback 으로 내려간다.
  }

  var nativeDevLoadingView = getDirectNativeDevLoadingView();
  if (nativeDevLoadingView && typeof nativeDevLoadingView.showMessage === 'function') {
    return wrapNativeDevLoadingView(nativeDevLoadingView);
  }

  try {
    if (typeof require === 'function') {
      var mod = require('./DevLoadingView');
      return mod && (mod.default || mod) ? mod.default || mod : null;
    }
  } catch {
    // RN module resolution 실패 시 fallback 으로 내려간다.
  }

  return null;
}

function formatLogItem(item) {
  if (typeof item === 'string') return item;
  return prettyFormatImpl.format(item, {
    escapeString: true,
    highlight: true,
    maxDepth: 3,
    min: true,
    plugins: [prettyFormatImpl.plugins.ReactElement],
  });
}

function dismissRedBox() {
  try {
    if (require('./Platform').default.OS === 'ios') {
      require('../NativeModules/specs/NativeRedBox').default.dismiss();
    } else {
      require('../Core/NativeExceptionsManager').default.dismissRedbox();
    }
  } catch {
    // 띄울 수 없는 환경에는 닫을 것도 없다.
  }
}

function clearErrors() {
  dismissRedBox();
  try {
    require('../LogBox/LogBox').default.clearAllLogs();
  } catch {
    // LogBox 가 없는 환경.
  }
}

// 앱에 들어 있는 번들은 서버가 그 모듈을 모르므로 갱신할 수 없다.
function isBundleFromServer() {
  try {
    return require('../Core/Devtools/getDevServer').default().bundleLoadedFromServer !== false;
  } catch {
    return true;
  }
}

function reload() {
  // Reuse __zntc_reload() from ZNTC HMR runtime (injected via --dev mode)
  if (typeof __zntc_reload === 'function') {
    __zntc_reload();
  } else if (typeof location !== 'undefined') {
    location.reload();
  }
}

function applyModules(modules) {
  // 적용하면서 나는 오류는 남아야 하므로 먼저 지운다.
  clearErrors();
  // hmr-client debug — __ZNTC_HMR_DEBUG__ true 시에만 update 도착/주입
  // 진행 로그 출력. 터미널 forwarding 여부와 별개로 기본 비활성화.
  var hmrDebug = typeof __ZNTC_HMR_DEBUG__ !== 'undefined' ? __ZNTC_HMR_DEBUG__ : false;
  if (hmrDebug) console.log('[ZNTC HMR] applying', modules.length, 'modules');
  if (modules.length === 0) return;
  var applyFn =
    typeof __zntc_apply_update === 'function' ? __zntc_apply_update : global.__zntc_apply_update;
  if (typeof applyFn !== 'function') {
    // 런타임 주입 누락 진단.
    console.warn('[ZNTC HMR] __zntc_apply_update not available');
    return;
  }
  try {
    applyFn(modules);
    if (hmrDebug) console.log('[ZNTC HMR] apply OK');
  } catch (e) {
    // 항상 출력 — apply 실패는 silent 면 안 됨. 사용자 진단 정보.
    console.error('[ZNTC HMR] __zntc_apply_update threw:', e);
  }
}

var HMRClient = {
  _socket: null,
  _enabled: true,
  // Fast Refresh 를 끈 동안 온 것. 켤 때 적용한다. 모듈마다 마지막 코드만 남긴다.
  _stashedModules: [],
  _stashedReload: false,
  _compileError: null,
  // 서버와 끊긴 이유. 다시 연결하려면 앱을 새로 읽어야 한다.
  _unavailable: null,
  _didConnect: false,
  _pendingLogs: [],
  // 중첩 update 카운트 — 마지막 update-done 에서만 배너 hide.
  _pendingUpdates: 0,
  // lazy cache — 첫 호출 때 1회 lookup (native module 가 setup 시점엔 아직 미로드).
  // socket.onclose 에서 invalidate — reconnect 시 module 상태 재조회.
  _devLoadingView: null,

  _safeCallDlv: function (method, args) {
    if (this._devLoadingView == null) this._devLoadingView = getDevLoadingView();
    var dlv = this._devLoadingView;
    if (dlv && typeof dlv[method] === 'function') {
      try {
        dlv[method].apply(dlv, args);
      } catch {
        // DevLoadingView 호출 실패는 HMR 동작과 무관 — 무시
      }
    }
  },

  _setUnavailable: function (reason) {
    if (this._unavailable !== null) return;
    this._unavailable = reason;
    this._pendingUpdates = 0;
    this._safeCallDlv('hide', []);
    // 서버 없이 앱만 쓰는 사람에게는 알리지 않는다.
    if (this._enabled && this._didConnect) {
      this._safeCallDlv('showMessage', [
        'Fast Refresh disconnected. Reload app to reconnect.',
        'error',
        { dismissButton: true },
      ]);
      console.warn(reason);
    }
  },

  _stash: function (modules) {
    var ids = modules.map(function (module) {
      return module.id;
    });
    this._stashedModules = this._stashedModules
      .filter(function (module) {
        return ids.indexOf(module.id) < 0;
      })
      .concat(modules);
  },

  // 오류를 던져야 LogBox 가 파일과 코드를 보여 주는 문법 오류 화면을 띄운다.
  _showCompileError: function () {
    var message = this._compileError;
    if (message === null) return;
    this._compileError = null;
    // 이미 떠 있는 실행 오류보다 새 문법 오류가 먼저다.
    dismissRedBox();
    var error = new Error(message);
    // 이 오류의 stack 은 이 파일이라 되짚을 필요가 없다.
    error.preventSymbolication = true;
    throw error;
  },

  _showRefreshing: function () {
    this._showTime = Date.now();
    this._safeCallDlv('showMessage', ['Refreshing...', 'refresh']);
  },

  // ZNTC 의 HMR apply 는 동기라 update-start→update-done 이 거의 즉시 일어난다.
  // 그대로 hide 하면 'Refreshing...' 배너가 한 프레임도 못 그려지고 사라진다.
  // 최소 표시 시간(MIN_SHOW_MS)을 보장해 Metro 와 체감을 맞춘다. 그 사이 새 update 가
  // 시작되면(_pendingUpdates>0) hide 를 건너뛰어 배너를 유지한다.
  _hideRefreshing: function () {
    var self = this;
    var MIN_SHOW_MS = 300;
    var elapsed = Date.now() - (self._showTime || 0);
    if (elapsed >= MIN_SHOW_MS) {
      self._safeCallDlv('hide', []);
      return;
    }
    setTimeout(function () {
      // 끊겼다는 안내는 사용자가 닫을 때까지 남긴다.
      if (self._pendingUpdates === 0 && self._unavailable === null) self._safeCallDlv('hide', []);
    }, MIN_SHOW_MS - elapsed);
  },

  enable: function () {
    if (this._unavailable !== null) throw new Error(this._unavailable);
    this._enabled = true;
    if (this._stashedReload) {
      reload();
      return;
    }
    var modules = this._stashedModules;
    this._stashedModules = [];
    if (modules.length > 0) {
      this._showRefreshing();
      applyModules(modules);
      this._hideRefreshing();
    }
    this._showCompileError();
  },

  disable: function () {
    this._enabled = false;
  },

  registerBundle: function (_requestUrl) {
    // No-op: ZNTC bundler does not require bundle registration
  },

  _sendLog: function (level, data) {
    var socket = this._socket;
    if (!socket || socket.readyState !== 1 || socket.bufferedAmount > BUFFER_LIMIT) {
      return false;
    }
    try {
      var formatted = Array.prototype.map.call(data || [], function (item) {
        return formatLogItem(item);
      });
      socket.send(JSON.stringify({ type: 'log', level: level, data: formatted }));
      return true;
    } catch {
      return false;
    }
  },

  _flushPendingLogs: function () {
    var pending = this._pendingLogs;
    this._pendingLogs = [];
    for (var i = 0; i < pending.length; i++) {
      this._sendLog(pending[i][0], pending[i][1]);
    }
  },

  log: function (level, data) {
    if (this._sendLog(level, data)) return;
    if (!this._socket) {
      this._pendingLogs.push([level, data]);
      if (this._pendingLogs.length > 100) {
        this._pendingLogs.shift();
      }
    }
  },

  setup: function (platform, bundleEntry, host, port, isEnabled, scheme) {
    if (this._socket != null) {
      return;
    }
    if (!isBundleFromServer()) {
      console.log('Fast Refresh is off: the bundle was not loaded from a dev server.');
      return;
    }
    var protocol = scheme === 'https' ? 'wss' : 'ws';
    var portPart = port != null && port !== '' ? ':' + port : '';
    // The query tells a server that also runs Metro whose client this is.
    var wsUrl = protocol + '://' + host + portPart + '/hot?bundler=zntc';
    var socket = new (typeof WebSocket !== 'undefined' ? WebSocket : global.WebSocket)(wsUrl);
    this._socket = socket;
    this._enabled = isEnabled !== false;
    this._unavailable = null;

    var self = this;

    socket.onopen = function () {
      socket.send(
        JSON.stringify({
          type: 'hmr:connected',
          bundleEntry: bundleEntry,
          platform: platform,
        }),
      );
      self._flushPendingLogs();
    };

    socket.onmessage = function (event) {
      var msg;
      try {
        msg = JSON.parse(event.data);
      } catch (e) {
        console.warn('[ZNTC HMR] Invalid message', e);
        return;
      }
      self._receive(msg);
    };

    socket.onerror = function (event) {
      // 연결되어 있었다면 바로 뒤에 오는 onclose 가 알린다.
      if (self._didConnect) return;
      self._setUnavailable(
        'Cannot connect to the ZNTC dev server.\n\n' +
          'Ensure that it is running and available on the same network.\n\n' +
          'URL: ' +
          wsUrl +
          (event && event.message ? '\n\nError: ' + event.message : ''),
      );
    };

    socket.onclose = function (event) {
      var code = event && event.code;
      var normal = code == null || code === 1000 || code === 1005;
      self._setUnavailable(
        'Disconnected from the ZNTC dev server' +
          (normal ? '.' : ' (' + code + ': "' + (event.reason || '') + '").') +
          '\n\nTo reconnect:\n' +
          '- Ensure that the dev server is running and available on the same network\n' +
          '- Reload this app',
      );
      // DevLoadingView cache 무효화 — reconnect 시 module 상태 변경 가능.
      self._devLoadingView = null;
      self._socket = null;
    };
  },

  _receive: function (msg) {
    switch (msg.type) {
      case 'hmr:update-start':
        this._pendingUpdates++;
        this._compileError = null;
        this._didConnect = true;
        // initial sequence (connect 시 로딩바 dismiss 용) 는 실제 코드 변경이
        // 아니므로 "Refreshing..." 배너 노출 skip.
        if (this._enabled && !msg.isInitialUpdate) {
          this._showRefreshing();
        }
        break;
      case 'hmr:update':
        if (this._enabled) applyModules(msg.modules || []);
        else this._stash(msg.modules || []);
        break;
      case 'hmr:update-done':
        if (this._pendingUpdates > 0) this._pendingUpdates--;
        if (this._pendingUpdates === 0) {
          this._hideRefreshing();
        }
        break;
      case 'hmr:reload':
        if (this._enabled) reload();
        else this._stashedReload = true;
        break;
      case 'hmr:error':
        // LogBox 는 이 접두사로 문법 오류 화면을 고른다.
        this._compileError = 'TransformError ' + (msg.body ? msg.body.message : msg.message);
        if (this._enabled) this._showCompileError();
        break;
      default:
        break;
    }
  },
};

// RN의 setUpBatchedBridge가 require('HMRClient').default로 접근하므로 default export 필요
module.exports = HMRClient;
module.exports.default = HMRClient;
