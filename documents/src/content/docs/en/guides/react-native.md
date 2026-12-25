---
title: React Native
description: Build and serve a React Native CLI project with ZNTC.
---

ZNTC ships a `--platform=react-native` preset that emits **Metro-compatible** RN bundles. No extra adapter is required — `zntc dev` / `zntc --bundle` plug straight into an RN CLI project. For Expo projects, see [React Native + Expo](/zntc/en/guides/react-native-expo/).

## Project layout

```text
my-rn-app/
├── index.js                # entry — calls registerRootComponent
├── App.tsx
├── ios/                    # native shell (RN CLI)
├── android/                # native shell (RN CLI)
├── zntc.config.ts          # ZNTC config
└── package.json
```

## Automatic setup (RN CLI projects)

The fastest way to add ZNTC to an existing RN CLI project is `@zntc/init`. It patches `package.json` scripts and writes `zntc.config.ts` — it does not generate a new native shell.

`zntc-init` takes a mode as its first argument; for RN it's `react-native` (omitting the mode falls back to `react-native` for backward compatibility). Other modes — `vite`, `rspack`, `web` — are covered by their own guides.

```bash
npx @zntc/init react-native
npx @zntc/init react-native --platform=android
npx @zntc/init --help
```

What it does:

- Adds `@zntc/core`, `@zntc/react-native` to dev dependencies.
- Replaces `start` with `zntc dev --platform=react-native --rn-platform=<ios|android> index.js`.
- Adds `bundle:ios`, `bundle:android` ZNTC bundle commands.
- Preserves existing Metro commands as `start:metro`, `bundle:metro:ios`, `bundle:metro:android` fallbacks.
- Writes a default `zntc.config.ts` if missing; existing files are not overwritten without `--force`.

Help output:

```text
Usage: zntc-init <mode> [options]

Modes:
  react-native    Overlay ZNTC onto an existing React Native CLI project
  vite            Overlay ZNTC onto an existing Vite project (@zntc/vite-plugin)
  rspack          Overlay ZNTC onto an existing Rspack/Webpack project (@zntc/rspack-loader)
  web             Scaffold a standalone ZNTC web project (no Vite/Rspack)

Common options:
  --root <dir>                Project root (default: cwd)
  --zntc-version <range>      Version range for @zntc packages (default: latest)
  --package-manager <pm>      Install command hint: bun, npm, pnpm, or yarn
  --force                     Overwrite existing files where the mode allows
  --dry-run                   Print planned changes without writing files
  --help, -h                  Show this help message

react-native options:
  --platform <ios|android>    Default platform for the start script (default: ios)
  --no-metro-fallback         Do not add Metro fallback scripts
  --commands                  Keep the scripts. Register ZNTC for react-native start and
                              bundle, for Xcode and for Gradle instead

rspack options:
  --bundler <rspack|webpack>  Force bundler choice (default: auto-detect)

web options:
  --name <pkg-name>           package.json name field (default: directory name)
  --framework <react|vanilla> Starter template (default: react)
```

### Common options

| Option                                     | Description                                                  |
| ------------------------------------------ | ------------------------------------------------------------ |
| `--root <dir>`                             | Project root. Defaults to cwd.                               |
| `--zntc-version <range>`                   | Version range for the `@zntc/*` packages (default: `latest`).|
| `--package-manager <bun\|npm\|pnpm\|yarn>` | Install-command hint printed after init.                     |
| `--force`                                  | Overwrite existing files where the mode allows.              |
| `--dry-run`                                | Print planned changes without writing files.                 |
| `--help`, `-h`                             | Show help.                                                   |

### react-native mode options

| Option                          | Description                                                    |
| ------------------------------- | -------------------------------------------------------------- |
| `--platform <ios\|android>`     | Default RN platform for the `start` script. Defaults to `ios`. |
| `--no-metro-fallback`           | Skip `start:metro` / `bundle:metro:*` fallback scripts.        |
| `--commands`                    | Keep the scripts and run the [`react-native` commands](#keep-the-react-native-commands) with ZNTC. |

## Manual setup

To author the same result yourself, write these two files.

### package.json scripts

```jsonc
{
  "scripts": {
    "start": "zntc dev --platform=react-native --rn-platform=ios index.js",
    "bundle:ios": "zntc --bundle index.js --platform=react-native --rn-platform=ios --minify -o ios/main.jsbundle",
    "bundle:android": "zntc --bundle index.js --platform=react-native --rn-platform=android --minify -o android/app/src/main/assets/index.android.bundle",

    "start:metro": "react-native start",
    "bundle:metro:ios": "react-native bundle --platform ios --entry-file index.js --bundle-output ios/main.jsbundle",
    "bundle:metro:android": "react-native bundle --platform android --entry-file index.js --bundle-output android/app/src/main/assets/index.android.bundle"
  }
}
```

### zntc.config.ts

```ts
import { dirname } from "node:path";
import { fileURLToPath } from "node:url";

const __filename = fileURLToPath(import.meta.url);
const __dirname = dirname(__filename);

export default {
  root: __dirname,
  entry: "index.js",
  dev: true,
  minify: false,
  transformer: {
    babel: {},
  },
  serializer: {
    polyfills: [],
    prelude: [],
  },
  server: {
    port: 8081,
    host: "localhost",
    useGlobalHotkey: true,
    forwardClientLogs: true,
  },
};
```

### Reusing an existing metro.config.js

ZNTC does not auto-discover `metro.config.js`. If you already have one, import it from `zntc.config.ts` and add only the entry/server defaults ZNTC needs. The Metro config may export either an object or an async function.

```ts
import { dirname } from "node:path";
import { fileURLToPath } from "node:url";

const __filename = fileURLToPath(import.meta.url);
const __dirname = dirname(__filename);

const metroConfigModule = await import("./metro.config.js");
const metroConfigExport = metroConfigModule.default ?? metroConfigModule;
const metroConfig =
  typeof metroConfigExport === "function" ? await metroConfigExport() : await metroConfigExport;

export default {
  ...metroConfig,
  root: __dirname,
  projectRoot: __dirname,
  entry: "index.js",
  dev: true,
  minify: false,
  resolver: {
    ...(metroConfig.resolver ?? {}),
    nodeModulesPaths: [...(metroConfig.resolver?.nodeModulesPaths ?? [])],
  },
  transformer: {
    ...(metroConfig.transformer ?? {}),
    babel: metroConfig.transformer?.babel ?? {},
  },
  serializer: {
    ...(metroConfig.serializer ?? {}),
    polyfills: metroConfig.serializer?.polyfills ?? [],
    prelude: metroConfig.serializer?.prelude ?? [],
  },
  server: {
    ...(metroConfig.server ?? {}),
    port: 8081,
    host: "localhost",
    useGlobalHotkey: true,
    forwardClientLogs: true,
  },
};
```

This keeps Metro config as the source of truth while attaching ZNTC's dev server. ZNTC reads Metro-shaped `resolver`, `transformer`, `serializer`, `server`, `watchFolders`, and `sourcemapSourcesRoot` fields and flattens them into the RN bundle input. Metro-only fields that are not implemented yet may emit a warning and be ignored.

## Keep the `react-native` commands

`npx react-native start`, `run-ios`, `run-android` and the release builds of Xcode and Gradle can use ZNTC instead of Metro. The scripts in `package.json` stay as they are.

`npx @zntc/init react-native --commands` does steps 1 to 3 for you. It doesn't change an existing `react-native.config.js`, but prints what to add.

1. Install `@zntc/core` and `@zntc/react-native` as dev dependencies.
2. Register the commands in `react-native.config.js` in the app root. They replace `start` and `bundle`.

   ```js
   module.exports = {
     commands: require("@zntc/react-native/commands"),
   };
   ```

3. Add one line to `ios/.xcode.env`. Without it Xcode ignores the registered commands and runs Metro through a script of React Native. In a monorepo, name the `node_modules` that `react-native` is really installed in.

   ```sh
   export CLI_PATH="$PROJECT_DIR/../node_modules/react-native/cli.js"
   ```

4. Gradle needs no change. If `android/app/build.gradle` sets `cliFile` or `bundleCommand`, remove them.

The commands take the options of the original ones: `--entry-file`, `--platform`, `--dev`, `--minify`, `--bundle-output`, `--sourcemap-output`, `--assets-dest`, `--asset-catalog-dest`, `--max-workers`, `--reset-cache`, `--port`, `--host`, `--https` / `--key` / `--cert`, `--watchFolders`, `--sourceExts` and so on.

- `--config` names a `zntc.config` file. A `metro.config.js` is skipped with a warning. Without the option, `zntc.config.*` in the app root is read.
- Options that only mean something to Metro, like `--transformer` or `--resolver-option`, are ignored with a warning.
- Like Metro, `start` listens on every address, so that devices in the same network can connect. Pass `--host localhost` or set `server.host` in the config to keep it to this machine.
- Xcode and Gradle still compile the bundle to bytecode and compose the source maps themselves. To get bytecode from a `bundle` you run on your own, add `--hermes-bytecode`.
- Only iOS and Android bundles are supported.

To go back to Metro, remove `commands` from `react-native.config.js` and the `CLI_PATH` line from `ios/.xcode.env`.

## Basic build commands

```bash
# Default (no sub-platform — shared bundle)
zntc --bundle index.js --platform=react-native -o bundle.js

# iOS
zntc --bundle index.js --platform=react-native --rn-platform=ios -o bundle.js

# Android
zntc --bundle index.js --platform=react-native --rn-platform=android -o bundle.js
```

`.ios.*` / `.android.*` extension resolution kicks in once a sub-platform is specified.

### `import()` and code splitting

React Native loads one file. `import()` works as usual: the module is in the bundle and runs when `import()` is
called for the first time.

`--splitting` (`splitting: true`) ends with an error. React Native has nothing that loads the other files, and
Hermes cannot run ES modules, which are the default output. An app with native code that loads files can split its
bundle with `--format=iife --splitting`. The app is then responsible for this:

- Run the shared chunks (`chunk-*.js`) before the entry file.
- Set `globalThis.__zntc_load_chunk` in the entry file: a function that gets the name of a file, runs that file and
  returns a promise that resolves afterwards.
- Add the other files to the app. `react-native bundle`, the dev server and `--hermes-bytecode` handle one file only.

### Extension resolution order

With `--rn-platform=ios`:

```
.ios.tsx → .ios.ts → .ios.jsx → .ios.js →
.native.tsx → .native.ts → .native.jsx → .native.js →
.tsx → .ts → .jsx → .js → .json
```

### main-fields

The RN platform sets `package.json` field order automatically:

```
react-native → browser → module → main
```

## Metro / `react-native bundle` compatibility flags

`zntc --bundle --platform=react-native` accepts the standard `react-native bundle` (Metro CLI) flags — a dropin layer so you can swap a `react-native bundle ...` call in `package.json` for `zntc --bundle ...`.

### Compatibility flags that do something

| Metro flag | Description |
|---|---|
| `--bundle-output <path>` | Bundle output path (treated like `-o`; used as a fallback when `-o` is not given) |
| `--sourcemap-output <path>` | Source map output path — implies sourcemap when set |
| `--source-map-url <url>` | Value for the trailing `//# sourceMappingURL` (default: the source map file name) |
| `--sourcemap-sources-root <dir>` | Source map `sourceRoot` (same meaning as `--source-root`) |
| `--sourcemap-use-absolute-path` | Use absolute paths for sources in the source map |
| `--assets-dest <dir>` | Where assets (images, fonts and so on) are copied, under the names and folders Metro uses. iOS gets the 1x/2x/3x files, or the next larger one if there is none of them. Android gets `drawable-*` / `raw` folders. `--dev` builds copy them too |
| `--asset-catalog-dest <dir>` | Puts the iOS images into `<dir>/RNAssets.xcassets` as imagesets. The folder has to exist, and the imagesets of an earlier build are removed. Other assets still go to `--assets-dest` |
| `--bundle-encoding <utf8\|utf16le\|ascii>` | Bundle file encoding (default `utf-8`) |
| `--reset-cache` | Invalidate the cache on startup |
| `--max-workers <n>` | Parallel worker count — alias of `--jobs` |
| `--no-interactive` | Disable terminal interactive actions (Metro UI compat) |
| `--watchFolders <a,b>` | Extra watch roots (Metro's camelCase form, comma-separated) — forwarded to the RN preset's watchFolders. Distinct from the native watcher's `--watch-folder` |
| `--sourceExts <a,b>` | Extra source extensions (Metro's camelCase form, comma-separated) |
| `--rn-project-root <dir>` | The RN preset's projectRoot. Defaults to cwd; set it for monorepo roots |

### Compatibility flags accepted but ignored

The parser accepts these so a `react-native bundle` invocation drops in as-is. They map to Metro stages (Hermes transform profile selection, Babel transformer arguments) that don't apply to ZNTC's graph bundler model. A stderr warning is emitted on use.

| Metro flag | Why it's ignored |
|---|---|
| `--unstable-transform-profile <name>` | Hermes transform profile — ZNTC auto-applies the Hermes matrix when `--platform=react-native` is set |
| `--transform-option key=value` | Metro's Babel transformer arguments — Babel itself is no longer a dependency. Customize transforms via `compiler` or plugins in `zntc.config.ts` |
| `--resolver-option key=value` | Metro graph-bundler-only resolver arguments — express your intent via ZNTC's resolver options (`resolveExtensions` / `mainFields` / `conditions` / `alias` / `fallback`) |

## Flow / Hermes / Watch

### Flow support

Flow is enabled automatically under `--platform=react-native`. Types are stripped from files with the `@flow` pragma. See [Flow Support](/zntc/en/guides/flow-support/) for details.

### Hermes compatibility

ZNTC's ES5 downleveling produces Hermes-compatible output.

```bash
zntc --bundle index.js --platform=react-native --target=hermes0.70 -o bundle.js
```

### Hermes bytecode

With `--hermes-bytecode` the output file holds Hermes bytecode instead of JavaScript. Use it when you build a bundle on its own, for example for an over-the-air update. Release builds of Xcode and Gradle compile the bundle themselves and don't need it.

```bash
zntc bundle index.js --platform=react-native --rn-platform=ios --hermes-bytecode \
  --bundle-output dist/main.jsbundle --sourcemap-output dist/main.jsbundle.map --assets-dest dist
```

- The compiler is the `hermesc` of the React Native version in your project, because an app can't load bytecode of another Hermes. Set the `HERMES_CLI_PATH` environment variable to pick a different one.
- The source map is composed, so a position in the bytecode leads straight to the original source. The id of `--sourcemap-debug-ids` is kept.
- `--dev` builds are optimized less to stay debuggable (`-Og`).

### Watch + NDJSON

Stream NDJSON events for external tooling:

```bash
zntc --bundle index.js --platform=react-native -o bundle.js --watch-json
```

```jsonl
{"type":"ready","files":2592,"bytes":123456}
{"type":"rebuild","success":true,"changed":["/src/app.tsx"],"modules":["/src/app.tsx"],"bytes":123456}
```

## Common options

### blockList

Compatible with Metro `resolver.blockList`. Absolute paths matching a pattern are dropped from the graph (the resolver fails them).

- `RegExp[]` or `string[]` (regex strings). Both forms can be mixed.
- Supported syntax: literals, `.*`, `^`, `$`, `\x` escapes. `|`, `[]`, `()`, `+?`, `\w\d` are not.
- Under `platform: "react-native"`, Metro's default patterns (`__tests__`, iOS/Android build folders, …) are prepended; user patterns are appended.

```ts
defineConfig({
  platform: "react-native",
  blockList: [/\.web\.tsx?$/, "fixtures/.*"],
});
```

### silentConsoleErrorPatterns

Selectively swallow noise like RN/Expo native-immutable-global polyfill conflicts. Injects a `console.error` setter intercept into the prologue.

- Empty/unset → the wrapper isn't emitted at all (vanilla RN CLI build pays zero dead code).
- The RN preset does not turn this on automatically (trigger is environment-specific).
- Orthogonal to `entryErrorGuard`.

```ts
defineConfig({
  platform: "react-native",
  silentConsoleErrorPatterns: ["^Failed to set polyfill\\.\\s+\\w+\\s+is not configurable\\.?$"],
});
```

### assetRegistry

Path to Metro's AssetRegistry module. Controls RN-style asset wrapping.

- `undefined`: decided by the platform preset. Under `platform: "react-native"`, defaults to `react-native/Libraries/Image/AssetRegistry`.
- `string`: wraps as `module.exports = require(path).registerAsset({...})`.
- `false`: disabled (asset exports become URL strings, like web).

### watchFolders / watchInclude / watchExclude

Metro `watchFolders` compatible. Adds watch roots that live outside the bundle graph.

```ts
defineConfig({
  platform: "react-native",
  watchFolders: ["../shared", "../design-tokens"],
  watchInclude: ["**/*.ts", "**/*.tsx"],
  watchExclude: ["**/__tests__/**"],
});
```

### moduleSpecifierMap

Cherry-pick rewrite for `import { x } from 'mod'` (equivalent to babel-plugin-lodash). Used to force tree-shaking on large RN packages. Only applies to: named specifiers, no alias, not type-only.

```ts
defineConfig({
  platform: "react-native",
  moduleSpecifierMap: { lodash: "lodash/{name}" },
});
// import { map } from 'lodash' → import map from 'lodash/map'
```

### runBeforeMain / polyfills / globalIdentifiers

Pre-main resources executed before the entry module.

- `polyfills: string[]` — executed first thing in the bundle (e.g. RN's `InitializeCore`).
- `runBeforeMain: string[]` — module paths run right before the entry.
- `globalIdentifiers: string[]` — globals reserved during scope hoisting (RN runtime: `__DEV__`, `__r`, `__d`, `__c`, …).

```ts
defineConfig({
  platform: "react-native",
  polyfills: ["react-native/Libraries/Core/InitializeCore.js"],
  runBeforeMain: ["./bootstrap.js"],
  globalIdentifiers: ["__DEV__", "__r", "__d", "__c", "global"],
});
```

### RN mode option reference

One-line summary of the RN-specific options.

| Option                 | Description                                                                                                                              |
| ---------------------- | ---------------------------------------------------------------------------------------------------------------------------------------- |
| `workletPluginVersion` | Reanimated worklet's `__pluginVersion`. Must match the installed `react-native-worklets` version, or you'll get a runtime error.         |
| `codegenTransform`     | Replaces `codegenNativeComponent(...)` in `*NativeComponent.{js,ts}` with an inline view config. Auto-enabled by the RN platform.        |
| `entryErrorGuard`      | Wraps the entry trigger in `try/catch + ErrorUtils.reportFatalError` (Metro `guardedLoadModule` equivalent). Auto-enabled.               |
| `strictExecutionOrder` | Demotes function declarations to in-factory assignments to prevent hoisting (Rolldown equivalent). Auto-enabled.                         |
| `configurableExports`  | Adds `configurable: true` to `Object.defineProperty` (RN / Hermes compatibility).                                                        |
| `reactRefresh`         | Enables React Fast Refresh.                                                                                                              |
| `devMode`              | Wraps modules in a `__zntc_register()` factory and injects the HMR runtime.                                                              |
| `rootDir`              | Base path for dev-mode module IDs.                                                                                                       |
| `collectModuleCodes`   | Collects per-module code in dev mode (used by HMR rebuilds).                                                                             |
| `workletTransform`     | Injects `__workletHash` / `__closure` / `__initData` into `"worklet"` directive functions. Auto-enabled.                                 |

## Dev server

`zntc dev --platform=react-native` starts a Metro-compatible dev server.

```bash
zntc dev --platform=react-native --rn-platform=ios index.js \
  --port=8081 --host=localhost
```

- Without an entry file, each platform looks for `index.<platform>.js` and then `index.js`.
- With `--rn-platform` that platform is built while the server starts. Without it, a platform is built when an app first asks for it.
- The port comes from `--port`, `server.port` in the config, the `RCT_METRO_PORT` environment variable, or is 8081. If a server of the same project already runs there, the command says so and ends. A port that something else uses is an error.
- The default address is `localhost`, which only this machine can reach. Pass `--host=0.0.0.0` for a real device on the same Wi-Fi.
- With `--certfile <path> --keyfile <path>` (PEM) the server speaks https. The app has to trust the certificate.

Endpoints (Metro-compatible):

- `GET /status` — packager liveness check (`packager-status:running`).
- `GET /index.bundle?platform=ios&dev=true` — main bundle. With `multipart/mixed` Accept, returns progress + bundle chunks.
- `GET /index.map?platform=ios` — source map (lazy, per-build cache).
- `GET /__zntc_hmr_map/<id>?platform=ios` — per-module HMR source map.
- `GET /assets/*`, `/node_modules/*` — asset registry (iOS @2x/@3x scale variants + 7-strategy package resolve). Only extensions in `resolver.assetExts` are served, and `.env` and key files not even then.
- `WS /hot` — HMR (`hmr:update-start` → `hmr:update` → `hmr:update-done` / `hmr:reload` / `hmr:error`).
- `POST /symbolicate` — reverse-map RN LogBox stack traces.
- `POST /reload` / `POST /devmenu` / `POST /open-url` — emits Metro-compatible messages.

If a file you save while the app runs cannot be built, the app shows the syntax error screen with the file, the line and the code. Saving the repaired file closes it, and the app keeps its state. What you save while Fast Refresh is off in the dev menu is applied when you turn it on again. When the server stops, the app says so. Start the server and reload the app to connect again.

Requests that a page of another website sends (an `Origin` that is neither this machine nor the `--host`) are refused with 403. Apps, emulators, tunnels and the React Native DevTools are not affected.

### Optional peer packages

The dev server lazy-loads some features; missing ones degrade gracefully:

| Package                                   | Feature                                                                                                                                              |
| ----------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------- |
| `@react-native-community/cli-server-api`  | `messageSocketEndpoint.broadcast` (`/reload` / `/devmenu` ws) + CLI websocket endpoints (`/message`, `/events`, `/debugger-proxy`).                  |
| `@react-native/dev-middleware`            | DevTools inspector / `/json` / `/open-debugger` / `/launch-js-devtools` / fusebox. Resolved per project — compatible with monkey-patchers like Rozenite. |

Install (recommended on RN 0.83+):

```bash
bun add -D @react-native-community/cli-server-api @react-native/dev-middleware
```

### Rozenite DevTools

Rozenite adds panels to RN DevTools through Metro middleware. ZNTC's dev server supports Metro-compatible `server.enhanceMiddleware`, so you can use the `withRozenite()` wrapper from `@rozenite/metro` directly in `zntc.config.ts`.

```ts
import { dirname } from "node:path";
import { fileURLToPath } from "node:url";

import { withRozenite } from "@rozenite/metro";

const __filename = fileURLToPath(import.meta.url);
const __dirname = dirname(__filename);

const config = {
  root: __dirname,
  entry: "index.js",
  server: {
    port: 8081,
    host: "localhost",
    forwardClientLogs: true,
  },
};

export default withRozenite(config as any, {
  enabled: true,
  include: ["@rozenite/controls-plugin", "@rozenite/require-profiler-plugin"],
});
```

For a complete Expo example and option-by-option explanation, see [React Native + Expo — Rozenite DevTools](/zntc/en/guides/react-native-expo/#rozenite-devtools).

### Keyboard shortcuts

In the dev server terminal (Metro-compatible):

- `r` — Reload
- `d` — Dev Menu
- `j` — DevTools (`POST /open-debugger`)
- `i` — iOS Simulator open (darwin only)
- `a` — Android Emulator open (requires `ANDROID_HOME`)
- `c` — Clear cache
- `?` — Help
- Ctrl+C / Ctrl+D — graceful shutdown

### Programmatic API

```ts
import { buildRnDevServerOptions, serveRn } from "@zntc/react-native";

const handle = await serveRn(
  buildRnDevServerOptions({
    bundle: {
      entry: "index.js",
      projectRoot: process.cwd(),
      rnPlatform: "ios",
      dev: true,
    },
    port: 8081,
    host: "localhost",
    enhanceMiddleware: (base, ctx) => (req, res, next) => {
      if (req.url?.startsWith("/rozenite/")) {
        // user-defined handling...
        return;
      }
      base(req, res, next);
    },
    symbolicator: {
      customizeFrame: async (frame) => ({
        collapse: frame.file?.includes("/node_modules/") ?? false,
      }),
    },
  }),
);

console.log(`Listening on ${handle.url}`);
// ... handle.stop() for graceful shutdown.
```

## Examples

Verification matrix (both use `bun run start:zntc` for the ZNTC dev server):

- [`examples/react-native-bare/`](https://github.com/ohah/zntc/tree/main/examples/react-native-bare) — RN 0.85 bare.
- [`examples/react-native-expo/`](https://github.com/ohah/zntc/tree/main/examples/react-native-expo) — Expo 55 / RN 0.83 (Expo Router).

## Compatibility

- RN `>= 0.83` peer-optional. `@zntc/react-native` matches the Hermes / RN-runtime HMRClient interface and Metro's `sourceMappingURL` route conventions.
- Runs on Node.js 24+. Bun 1.3+ is also supported through its Node-compatible runtime.
- The dev-server lifecycle uses `process` signal handlers to perform graceful shutdown on SIGINT / SIGTERM.
