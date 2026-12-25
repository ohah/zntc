// What the native side of a bridgeless React Native app gives to JavaScript, as far as an app needs
// it to draw its first screen. Runs before the bundle, in any engine with `print` and `setTimeout`.
// oxlint-disable-next-line no-unused-vars -- React Native's own files read it
var global = globalThis;
(function () {
  // React Native may replace Promise by one that needs this queue.
  var settled = Promise.resolve();
  var known = {
    PlatformConstants: {
      getConstants: () => ({
        forceTouchAvailable: false,
        interfaceIdiom: 'phone',
        osVersion: '26.0',
        systemName: 'iOS',
        isTesting: false,
        isDisableAnimations: false,
        reactNativeVersion: globalThis.REACT_NATIVE_VERSION,
      }),
    },
    DeviceInfo: {
      getConstants: () => {
        var screen = { width: 390, height: 844, scale: 3, fontScale: 1 };
        return { Dimensions: { window: screen, screen } };
      },
    },
    SourceCode: { getConstants: () => ({ scriptURL: 'http://localhost:8081/index.bundle' }) },
    AppState: {
      getConstants: () => ({ initialAppState: 'active' }),
      getCurrentAppState: (done) => done({ app_state: 'active' }),
    },
    I18nManager: { getConstants: () => ({ isRTL: false, doLeftAndRightSwapInRTL: true }) },
    Appearance: { getColorScheme: () => 'light' },
    SettingsManager: { getConstants: () => ({ settings: {} }) },
    NativeDOMCxx: { getBoundingClientRect: () => [0, 0, 390, 844] },
    NativeMicrotasksCxx: { queueMicrotask: (run) => void settled.then(run) },
  };
  // Every method that is asked for, with an empty object as its result.
  var any = (own) =>
    new Proxy(own, {
      get: (_, key) => (key in own ? own[key] : typeof key === 'symbol' ? undefined : () => ({})),
    });
  // Libraries that put functions on the global object.
  known.WorkletsModule = {
    installTurboModule() {
      globalThis.__workletsModuleProxy = any({});
      globalThis._WORKLET = false;
      return true;
    },
  };
  known.ReanimatedModule = {
    installTurboModule() {
      globalThis.__reanimatedModuleProxy = any({ getSettledUpdates: () => [] });
      return true;
    },
  };
  known.RNCSafeAreaContext = {
    getConstants: () => ({
      initialWindowMetrics: {
        insets: { top: 47, left: 0, right: 0, bottom: 34 },
        frame: { x: 0, y: 0, width: 390, height: 844 },
      },
    }),
  };
  var modules = {};
  // A module that is not listed has every method, and none of them returns anything.
  function moduleOf(name) {
    if (typeof name === 'symbol') return undefined;
    return (modules[name] ??= new Proxy(known[name] || {}, {
      get(own, key) {
        if (key in own) return own[key];
        if (typeof key === 'symbol' || /^(then|toJSON|__esModule|default)$/.test(key))
          return undefined;
        return key === 'getConstants' ? () => ({}) : () => {};
      },
    }));
  }
  var nothing = () => {};
  var callable = {};
  Object.assign(globalThis, {
    nativeModuleProxy: new Proxy({}, { get: (_, name) => moduleOf(name) }),
    __turboModuleProxy: moduleOf,
    nativeLoggingHook: (text, level) => print('LOG ' + level + ' ' + String(text).slice(0, 900)),
    RN$Bridgeless: true,
    RN$registerCallableModule: (name, get) => void (callable[name] = get),
    RN$handleException(error) {
      print('ERROR ' + ((error && error.stack) || error));
      return true;
    },
    RN$inExceptionHandler: () => false,
    RN$hasHandledFatalException: () => false,
    RN$notifyOfFatalException: nothing,
    RN$LegacyInterop_UIManager_getConstants: () => ({}),
    __nativeComponentRegistry__hasComponent: () => true,
    setImmediate: (run) => setTimeout(run, 0),
    setInterval: () => 0,
    requestAnimationFrame: (run) => setTimeout(run, 1),
    clearTimeout: nothing,
    clearImmediate: nothing,
    clearInterval: nothing,
    cancelAnimationFrame: nothing,
    nativeFabricUIManager: new Proxy(
      {
        createNode: (_, name) => ({ name, children: [] }),
        createChildSet: () => [],
        appendChild: (parent, child) => (parent.children.push(child), parent),
        appendChildToSet: (set, child) => void set.push(child),
        completeRoot: (_, set) => print('DRAWN ' + JSON.stringify(set).slice(0, 300)),
        unstable_DefaultEventPriority: 16,
        unstable_DiscreteEventPriority: 1,
        unstable_getCurrentEventPriority: () => 16,
      },
      { get: (own, key) => (key in own ? own[key] : nothing) },
    ),
    // The script calls this after the bundle, as the native side does.
    START_APP(name) {
      if (!callable.AppRegistry) throw new Error('the bundle did not register AppRegistry');
      callable.AppRegistry().runApplication(name, { rootTag: 11, initialProps: {}, fabric: true });
    },
  });
})();
