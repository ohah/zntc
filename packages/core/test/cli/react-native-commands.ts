import { cpSync, symlinkSync } from 'node:fs';
import { createRequire } from 'node:module';

import {
  describe,
  test,
  expect,
  beforeAll,
  afterAll,
  readdirSync,
  readFileSync,
  existsSync,
  join,
  readRedirectedProcessOutput,
  runNodeEval,
  spawn,
  findFreePort,
  waitForServer,
  shellQuote,
  RUNTIME,
  PROJECT_ROOT,
} from './helpers';
import { createReactNativeProject } from './react-native-project';

// The real command line and build script of React Native, without a native toolchain.
const requireFromRn = createRequire(join(PROJECT_ROOT, 'packages/react-native/package.json'));
function resolveOptional(name: string): string | undefined {
  try {
    return requireFromRn.resolve(name);
  } catch {
    return undefined;
  }
}
const communityCli = resolveOptional('@react-native-community/cli');
const realReactNative = join(PROJECT_ROOT, 'packages/react-native/node_modules/react-native');

describe.skipIf(!communityCli)('React Native CLI with @zntc/react-native/commands', () => {
  const { dir, put, remove } = createReactNativeProject();

  beforeAll(() => {
    put('index.js', "console.log('from the app', __DEV__); require('./src/logo.png');");
    put('src/logo.png', 'logo');
    put(
      'react-native.config.js',
      "module.exports = { commands: require('@zntc/react-native/commands') };",
    );
    put('node_modules/@zntc/.keep', '');
    symlinkSync(
      join(PROJECT_ROOT, 'packages/react-native'),
      join(dir, 'node_modules/@zntc/react-native'),
    );
    put('node_modules/react-native/cli.js', `require(${JSON.stringify(communityCli)}).run();`);
  });
  afterAll(remove);

  const cli = (...args: string[]) =>
    readRedirectedProcessOutput(
      [RUNTIME, 'node_modules/react-native/cli.js', ...args].map(shellQuote).join(' '),
      { cwd: dir, timeout: 30000 },
    );
  const load = (file: string) =>
    runNodeEval(
      `require('node:vm').runInThisContext(require('node:fs').readFileSync(${JSON.stringify(file)}, 'utf8'))`,
    ).stdout;

  test('bundle writes what Gradle asks for', () => {
    const { exitCode, stderr } = cli(
      'bundle',
      '--platform',
      'android',
      '--dev',
      'false',
      '--reset-cache',
      '--entry-file',
      'index.js',
      '--bundle-output',
      'gradle/index.android.bundle',
      '--assets-dest',
      'gradle/res',
      '--sourcemap-output',
      'gradle/packager.map',
      '--minify',
      'false',
      '--verbose',
    );
    expect(stderr).not.toContain('error');
    expect(exitCode).toBe(0);
    expect(load(join(dir, 'gradle/index.android.bundle'))).toContain('from the app false');
    expect(readdirSync(join(dir, 'gradle')).sort()).toEqual([
      'index.android.bundle',
      'packager.map',
      'res',
    ]);
    expect(existsSync(join(dir, 'gradle/res/drawable-mdpi/src_logo.png'))).toBe(true);
  }, 60000);

  test('a failed bundle fails the command, without the stack of the command', () => {
    put('broken.js', "require('./missing');");
    const args = ['--entry-file', 'broken.js', '--bundle-output', 'broken.bundle'];
    const { exitCode, stdout, stderr } = cli('bundle', ...args);
    expect(exitCode).toBe(1);
    expect(stderr).toContain('broken.js:1:9');
    expect(stdout + stderr).toContain('ZNTC stopped with exit code 1');
    expect(stdout + stderr).not.toContain('commands.cjs');
  }, 60000);

  test.skipIf(process.platform === 'win32' || !existsSync(realReactNative))(
    'the build phase of Xcode needs only CLI_PATH in .xcode.env',
    () => {
      cpSync(join(realReactNative, 'scripts'), join(dir, 'node_modules/react-native/scripts'), {
        recursive: true,
        dereference: true,
      });
      put('ios/.xcode.env', 'export CLI_PATH="$PROJECT_DIR/../node_modules/react-native/cli.js"\n');
      put('ios/Pods/.keep', '');
      put('build/App.app/.keep', '');
      const scripts = join(dir, 'node_modules/react-native/scripts');
      const { exitCode, stderr } = readRedirectedProcessOutput(
        `${shellQuote(join(scripts, 'xcode/with-environment.sh'))} ${shellQuote(join(scripts, 'react-native-xcode.sh'))}`,
        {
          cwd: join(dir, 'ios'),
          timeout: 30000,
          env: {
            ...process.env,
            CONFIGURATION: 'Release',
            PLATFORM_NAME: 'iphonesimulator',
            CONFIGURATION_BUILD_DIR: join(dir, 'build'),
            UNLOCALIZED_RESOURCES_FOLDER_PATH: 'App.app',
            PROJECT_DIR: join(dir, 'ios'),
            PODS_ROOT: join(dir, 'ios/Pods'),
            PODFILE_DIR: join(dir, 'ios'),
            REACT_NATIVE_PATH: join(dir, 'node_modules/react-native'),
            SOURCEMAP_FILE: join(dir, 'build/App.map'),
            USE_HERMES: 'false',
          },
        },
      );
      expect(stderr).not.toContain('Error');
      expect(exitCode).toBe(0);
      expect(stderr).toContain('copied 1 asset(s)');
      expect(load(join(dir, 'build/App.app/main.jsbundle'))).toContain('from the app false');
      expect(existsSync(join(dir, 'build/App.app/assets/src/logo.png'))).toBe(true);
      expect(JSON.parse(readFileSync(join(dir, 'build/App.map'), 'utf8')).version).toBe(3);
    },
    60000,
  );

  test('start serves the app, and stops with the command', async () => {
    const port = await findFreePort();
    const args = ['node_modules/react-native/cli.js', 'start', '--port', String(port)];
    const proc = spawn(RUNTIME, [...args, '--no-interactive'], { cwd: dir, stdio: 'ignore' });
    const exited = new Promise((done) => proc.once('exit', done));
    try {
      await waitForServer(port, 150);
      // `run-ios` and `run-android` look at both before they start another server.
      const status = await fetch(`http://localhost:${port}/status`);
      expect(await status.text()).toBe('packager-status:running');
      expect(status.headers.get('x-react-native-project-root')).toBe(dir);
      const bundle = await fetch(`http://localhost:${port}/index.bundle?platform=ios&dev=true`);
      expect(await bundle.text()).toContain('from the app');
    } finally {
      proc.kill('SIGTERM');
    }
    await exited;
    await expect(fetch(`http://localhost:${port}/status`)).rejects.toThrow();
  }, 60000);
});
