'use strict';

// `react-native start` and `react-native bundle` with ZNTC. In react-native.config.js:
//   module.exports = { commands: require('@zntc/react-native/commands') };
// The React Native CLI loads this file for every command, so it must stay CommonJS and cheap.

const { spawn } = require('node:child_process');
const path = require('node:path');

const PLATFORMS = ['ios', 'android'];

const toPath = (value) => path.resolve(value);
const toList = (value) => value.split(',');
const toBoolean = (value) => value !== 'false';
const toRepeated = (value, previous = []) => previous.concat(value);

const UNUSED = 'Option of Metro, ignored by ZNTC';
const CONFIG = 'Path to a zntc.config file';
const WORKERS = 'Number of threads. Defaults to the cores of the machine';

/** Options that only mean something to Metro, by the name they get in the parsed arguments. */
const METRO_ONLY = {
  transformer: '--transformer',
  unstableTransformProfile: '--unstable-transform-profile',
  readGlobalCache: '--read-global-cache',
  resolverOption: '--resolver-option',
  assetPlugins: '--assetPlugins',
  customLogReporterPath: '--custom-log-reporter-path',
};

/** The React Native CLI prints the stack of an error too, which would hide the message here. */
function failure(message) {
  const error = new Error(message);
  error.stack = '';
  return error;
}

function warn(message) {
  console.warn(`warning: ${message}`);
}

/** Flags that `bundle` and `start` turn into the same options of `zntc`. */
function commonFlags(args) {
  for (const [name, flag] of Object.entries(METRO_ONLY)) {
    if (args[name] !== undefined) warn(`${flag} is an option of Metro and has no effect with ZNTC`);
  }
  const flags = [];
  if (args.config) {
    // BUNDLE_CONFIG in Xcode and bundleConfig in Gradle often still name it.
    if (path.basename(args.config).startsWith('metro.config.')) {
      warn(`--config ${args.config} is for Metro. ZNTC reads zntc.config instead`);
    } else {
      flags.push('--config', args.config);
    }
  }
  if (args.maxWorkers) flags.push(`--max-workers=${args.maxWorkers}`);
  if (args.resetCache) flags.push('--reset-cache');
  return flags;
}

function bundleFlags(args, root) {
  if (!args.entryFile) throw failure('Option "--entry-file <path>" is missing');
  if (!args.bundleOutput) throw failure('Option "--bundle-output <string>" is missing');
  if (!PLATFORMS.includes(args.platform)) {
    throw failure(`ZNTC bundles for ${PLATFORMS.join(' and ')}, not for "${args.platform}"`);
  }
  const flags = [
    '--bundle',
    args.entryFile,
    '--platform=react-native',
    `--rn-platform=${args.platform}`,
    `--rn-project-root=${root}`,
    `--bundle-output=${path.resolve(args.bundleOutput)}`,
    ...commonFlags(args),
  ];
  if (args.dev) flags.push('--dev', '--mode=development');
  if (args.minify ?? !args.dev) flags.push('--minify');
  if (args.sourcemapOutput) flags.push(`--sourcemap-output=${path.resolve(args.sourcemapOutput)}`);
  if (args.sourcemapSourcesRoot) {
    flags.push(`--sourcemap-sources-root=${args.sourcemapSourcesRoot}`);
  }
  if (args.sourcemapUseAbsolutePath) flags.push('--sourcemap-use-absolute-path');
  if (args.assetsDest) flags.push(`--assets-dest=${path.resolve(args.assetsDest)}`);
  if (typeof args.assetCatalogDest === 'string') {
    flags.push(`--asset-catalog-dest=${path.resolve(args.assetCatalogDest)}`);
  }
  if (args.bundleEncoding) flags.push(`--bundle-encoding=${args.bundleEncoding}`);
  if (args.hermesBytecode) flags.push('--hermes-bytecode');
  return flags;
}

function startFlags(args, root) {
  if (args.https && !(args.key && args.cert)) {
    throw failure('"--https" needs "--key <path>" and "--cert <path>"');
  }
  const flags = ['dev', '--platform=react-native', `--rn-project-root=${root}`];
  // Empty, unless given: devices in the network connect too, as long as the config names no host.
  flags.push(`--host=${args.host ?? ''}`, ...commonFlags(args));
  if (args.port) flags.push(`--port=${args.port}`);
  if (args.watchFolders) flags.push(`--watchFolders=${args.watchFolders.join(',')}`);
  if (args.sourceExts) flags.push(`--sourceExts=${args.sourceExts.join(',')}`);
  if (args.https) flags.push('--keyfile', args.key, '--certfile', args.cert);
  if (args.interactive === false) flags.push('--no-interactive');
  return flags;
}

/** Runs the CLI of @zntc/core, which loads zntc.config and .env files like `zntc` does. */
function run(flags, root, env) {
  const cli = path.join(path.dirname(require.resolve('@zntc/core')), '../bin/zntc.mjs');
  const child = spawn(process.execPath, [cli, ...flags], {
    cwd: root,
    env: { ...process.env, ...env },
    stdio: 'inherit',
  });
  // Ctrl+C reaches both processes. This one has to outlive the server it waits for.
  const signals = ['SIGINT', 'SIGTERM', 'SIGHUP'];
  const forward = (signal) => child.kill(signal);
  for (const signal of signals) process.on(signal, forward);
  return new Promise((resolve, reject) => {
    child.once('error', reject);
    child.once('exit', (code, signal) => {
      for (const name of signals) process.off(name, forward);
      if (code === 0) resolve();
      else reject(failure(`ZNTC stopped with ${signal ?? `exit code ${code}`}`));
    });
  });
}

module.exports = [
  {
    name: 'bundle',
    description: 'Build the bundle for the provided JavaScript entry file with ZNTC.',
    func: (_argv, { root }, args) =>
      run(bundleFlags(args, root), root, { NODE_ENV: args.dev ? 'development' : 'production' }),
    options: [
      {
        name: '--entry-file <path>',
        description: 'Path to the root JS file, either absolute or relative to the project root',
      },
      {
        name: '--platform <string>',
        description: 'Either "ios" or "android"',
        default: 'ios',
      },
      {
        name: '--dev [boolean]',
        description: 'If false, warnings are disabled and the bundle is minified',
        parse: toBoolean,
        default: true,
      },
      {
        name: '--minify [boolean]',
        description: 'Whether the bundle is minified. Defaults to the opposite of --dev',
        parse: toBoolean,
      },
      { name: '--bundle-output <string>', description: 'File to write the bundle to' },
      {
        name: '--bundle-encoding <string>',
        description: 'Encoding of the bundle, one that Buffer knows. Defaults to utf8',
      },
      { name: '--max-workers <number>', description: WORKERS, parse: Number },
      {
        name: '--sourcemap-output <string>',
        description: 'File to write the source map of the bundle to',
      },
      {
        name: '--sourcemap-sources-root <string>',
        description: 'Directory the sources in the source map are relative to',
      },
      {
        name: '--sourcemap-use-absolute-path',
        description: 'Name the sources in the source map by their full path',
      },
      {
        name: '--assets-dest <string>',
        description: 'Directory to copy the assets of the bundle to',
      },
      {
        name: '--asset-catalog-dest [string]',
        description: 'Directory with an RNAssets.xcassets to put the images in (iOS)',
      },
      {
        name: '--hermes-bytecode',
        description:
          'Write Hermes bytecode instead of JavaScript. Xcode and Gradle do this on their own',
      },
      { name: '--reset-cache', description: 'Removes cached files' },
      { name: '--config <string>', description: CONFIG, parse: toPath },
      { name: '--transformer <string>', description: UNUSED },
      { name: '--unstable-transform-profile <string>', description: UNUSED },
      { name: '--read-global-cache', description: UNUSED },
      { name: '--resolver-option <string...>', description: UNUSED, parse: toRepeated },
      // react-native-xcode.sh passes them for its own script. The config is already loaded here.
      { name: '--config-cmd <string>', description: 'Ignored' },
      { name: '--load-config <string>', description: 'Ignored' },
    ],
  },
  {
    name: 'start',
    description: 'Start the React Native development server of ZNTC.',
    func: (_argv, config, args) => {
      const root = args.projectRoot ?? config.root;
      return run(startFlags(args, root), root);
    },
    options: [
      { name: '--port <number>', description: 'Defaults to 8081', parse: Number },
      {
        name: '--host <string>',
        description: 'Address to listen on. Defaults to all of them',
        default: '',
      },
      {
        name: '--projectRoot <path>',
        description: 'Path to a custom project root',
        parse: toPath,
      },
      {
        name: '--watchFolders <list>',
        description: 'More folders to watch, separated by commas',
        parse: (value) => toList(value).map(toPath),
      },
      {
        name: '--sourceExts <list>',
        description: 'Extensions of source files, separated by commas',
        parse: toList,
      },
      { name: '--max-workers <number>', description: WORKERS, parse: Number },
      { name: '--reset-cache, --resetCache', description: 'Removes cached files' },
      { name: '--https', description: 'Enables https connections to the server' },
      { name: '--key <path>', description: 'Path to the SSL key', parse: toPath },
      { name: '--cert <path>', description: 'Path to the SSL certificate', parse: toPath },
      { name: '--config <string>', description: CONFIG, parse: toPath },
      { name: '--no-interactive', description: 'Disables interactive mode' },
      { name: '--client-logs', description: 'Ignored, ZNTC shows the logs of the app anyway' },
      { name: '--assetPlugins <list>', description: UNUSED, parse: toList },
      { name: '--transformer <string>', description: UNUSED },
      {
        name: '--custom-log-reporter-path, --customLogReporterPath <string>',
        description: UNUSED,
      },
    ],
  },
];
