import {
  describe,
  test,
  expect,
  beforeAll,
  afterAll,
  mkdtempSync,
  writeFileSync,
  readdirSync,
  readFileSync,
  rmSync,
  existsSync,
  mkdirSync,
  tmpdir,
  join,
  runCli,
  runNodeEval,
  spawnSync,
  PROJECT_ROOT,
} from './helpers';

// A project with just enough of React Native to run its bundle in Node.
describe('CLI: files of a React Native bundle', () => {
  let dir: string;
  let run = 0;

  const put = (path: string, text: string) => {
    mkdirSync(join(dir, path, '..'), { recursive: true });
    writeFileSync(join(dir, path), text);
  };

  beforeAll(() => {
    dir = mkdtempSync(join(tmpdir(), 'zntc-cli-rn-output-'));
    const rn = 'node_modules/react-native';
    put('package.json', '{"name":"app"}');
    put(`${rn}/package.json`, '{"name":"react-native","version":"0.85.0","main":"index.js"}');
    put(`${rn}/index.js`, "exports.cycle = require('./cycle');");
    put(`${rn}/cycle.js`, "exports.back = () => require('./index');");
    put(`${rn}/rn-get-polyfills.js`, 'module.exports = () => [];');
    put(`${rn}/Libraries/Core/InitializeCore.js`, '');
    put(
      `${rn}/Libraries/Image/AssetRegistry.js`,
      'exports.registerAsset = (asset) => console.log(JSON.stringify(asset));',
    );
    for (const name of ['logo.png', 'logo@2x.png', 'logo@4x.png', 'big@4x.png', 'beep.mp3']) {
      put(`src/${name}`, name);
    }
    put(
      'index.js',
      "require('react-native'); require('./src/logo.png'); require('./src/big.png'); require('./src/beep.mp3');",
    );
  });

  afterAll(() => rmSync(dir, { recursive: true, force: true }));

  function bundle(platform: string, ...flags: string[]) {
    const out = join(dir, `out${run++}`);
    const file = join(out, 'main.jsbundle');
    const { exitCode, stderr } = runCli(
      ['bundle', 'index.js', '--platform=react-native', `--rn-platform=${platform}`].concat(
        `--bundle-output=${file}`,
        flags.map((flag) => flag.replace('OUT', out)),
      ),
      { cwd: dir },
    );
    return { out, file, exitCode, stderr };
  }

  /** The assets that the bundle registers while it runs. */
  function registered(file: string): Array<{ name: string; type: string; scales: number[] }> {
    const { stdout, stderr } = runNodeEval(
      `require('node:vm').runInThisContext(require('node:fs').readFileSync(${JSON.stringify(file)}, 'utf8'))`,
    );
    expect(stderr).toBe('');
    return stdout
      .trim()
      .split('\n')
      .map((line) => JSON.parse(line));
  }

  // A development bundle comes with its source map.
  const list = (path: string) =>
    (readdirSync(path, { recursive: true, withFileTypes: true }) as any[])
      .filter((entry) => entry.isFile() && !entry.name.endsWith('.map'))
      .map((entry) => join(entry.parentPath, entry.name).slice(path.length + 1))
      .sort();

  for (const mode of [[], ['--dev']]) {
    test(`the assets an app looks for are copied ${mode.join('') || 'in a release build'}`, () => {
      const ios = bundle('ios', '--assets-dest=OUT/app', ...mode);
      expect(ios.exitCode).toBe(0);
      expect(ios.stderr).not.toContain('ircular');
      expect(registered(ios.file).map(({ name, type }) => `${name}.${type}`)).toEqual([
        'logo.png',
        'big.png',
        'beep.mp3',
      ]);
      // Nothing else: a hashed copy next to the bundle would end up in the app as well.
      expect(list(ios.out)).toEqual([
        'app/assets/src/beep.mp3',
        'app/assets/src/big@4x.png',
        'app/assets/src/logo.png',
        'app/assets/src/logo@2x.png',
        'main.jsbundle',
      ]);

      const android = bundle('android', '--assets-dest=OUT/res', ...mode);
      expect(android.exitCode).toBe(0);
      expect(list(android.out)).toEqual([
        'main.jsbundle',
        'res/drawable-mdpi/src_logo.png',
        'res/drawable-xhdpi/src_logo.png',
        'res/drawable-xxxhdpi/src_big.png',
        'res/drawable-xxxhdpi/src_logo.png',
        'res/raw/keep.xml',
        'res/raw/src_beep.mp3',
      ]);
    });
  }

  test('--asset-catalog-dest replaces the images of the last build', () => {
    const stale = join(dir, 'catalog/RNAssets.xcassets/old.imageset');
    mkdirSync(stale, { recursive: true });
    const flags = ['--assets-dest=OUT/app', `--asset-catalog-dest=${join(dir, 'catalog')}`];
    const { out, exitCode } = bundle('ios', ...flags);
    expect(exitCode).toBe(0);
    expect(existsSync(stale)).toBe(false);
    expect(list(join(dir, 'catalog/RNAssets.xcassets'))).toEqual([
      'src_big.imageset/Contents.json',
      'src_big.imageset/src_big@3x.png',
      'src_logo.imageset/Contents.json',
      'src_logo.imageset/src_logo.png',
      'src_logo.imageset/src_logo@2x.png',
    ]);
    expect(list(out)).toEqual(['app/assets/src/beep.mp3', 'main.jsbundle']);
  });

  test('the source map belongs to the bundle, also with a debug id', () => {
    const { out, file, exitCode } = bundle(
      'ios',
      '--sourcemap-output=OUT/maps/app.map',
      '--sourcemap-debug-ids',
      '--max-workers=2',
    );
    expect(exitCode).toBe(0);
    const comments = readFileSync(file, 'utf8')
      .split('\n')
      .filter((line) => line.startsWith('//# '));
    const map = JSON.parse(readFileSync(join(out, 'maps/app.map'), 'utf8'));
    expect(map.debugId).toMatch(/^[0-9a-f-]{36}$/);
    // One link, without the directory of the machine that built the app.
    expect(comments).toEqual([`//# debugId=${map.debugId}`, '//# sourceMappingURL=app.map']);
  });

  // The Hermes of the repository instead of the one that belongs to a React Native version,
  // because it comes with a virtual machine to run the bytecode in.
  const hermes = join(
    PROJECT_ROOT,
    'node_modules/hermes-engine-cli',
    process.platform === 'darwin' ? 'osx-bin' : 'linux64-bin',
  );
  const compose = join(
    PROJECT_ROOT,
    'packages/react-native/node_modules/react-native/scripts/compose-source-maps.js',
  );
  const canRunHermes = existsSync(join(hermes, 'hermes')) && existsSync(compose);

  test.skipIf(!canRunHermes)('--hermes-bytecode runs, and its map leads to the source', () => {
    put(
      'node_modules/react-native/scripts/compose-source-maps.js',
      `require(${JSON.stringify(compose)});`,
    );
    put('src/boom.js', "\n\nexports.boom = () => {\n  throw new Error('from the source');\n};\n");
    put(
      'boom.js',
      "print('hello'); try { require('./src/boom').boom(); } catch (e) { print(e.stack); }",
    );
    const out = join(dir, 'hbc');
    const { exitCode, stderr } = runCli(
      [
        'bundle',
        'boom.js',
        '--platform=react-native',
        '--rn-platform=ios',
        '--hermes-bytecode',
      ].concat([
        '--sourcemap-debug-ids',
        '--sourcemap-output=hbc/app.map',
        '-o',
        'hbc/main.jsbundle',
      ]),
      { cwd: dir, env: { ...process.env, HERMES_CLI_PATH: join(hermes, 'hermesc') } },
    );
    expect(stderr).not.toContain('error');
    expect(exitCode).toBe(0);

    const result = spawnSync(join(hermes, 'hermes'), ['-b', join(out, 'main.jsbundle')]);
    const [hello, message, frame] = result.stdout.toString().split('\n');
    expect([hello, message]).toEqual(['hello', 'Error: from the source']);
    const address = Number(/address at .*:1:(\d+)\)/.exec(frame!)?.[1]);
    const mapFile = join(out, 'app.map');
    const { stdout } = runNodeEval(
      `const { SourceMap } = require('node:module');
      const map = new SourceMap(JSON.parse(require('node:fs').readFileSync(${JSON.stringify(mapFile)}, 'utf8')));
      const { originalSource, originalLine } = map.findEntry(0, ${address - 1});
      console.log(originalSource.split('/').slice(-2).join('/') + ':' + (originalLine + 1));`,
    );
    expect(stdout.trim()).toBe('src/boom.js:4');
    expect(JSON.parse(readFileSync(mapFile, 'utf8')).debugId).toMatch(/^[0-9a-f-]{36}$/);
  });

  test('--hermes-bytecode says what it needs, and writes nothing without a compiler', () => {
    const { out, exitCode, stderr } = bundle('ios', '--hermes-bytecode');
    expect(exitCode).toBe(1);
    expect(stderr).toContain('hermesc was not found for react-native 0.85.0');
    expect(existsSync(out)).toBe(false);
    const failing = (...args: string[]) => {
      const result = runCli(['bundle', 'index.js', '--hermes-bytecode', ...args], { cwd: dir });
      expect(result.exitCode).toBe(1);
      return result.stderr;
    };
    expect(failing('--platform=react-native')).toContain('needs an output file');
    expect(failing('-o', 'x.js')).toContain('zntc bundle --platform=react-native');
    expect(existsSync(join(dir, 'x.js'))).toBe(false);
  });

  test('says when the assets are not copied', () => {
    const { out, stderr } = bundle('ios');
    expect(stderr).toContain('uses 3 asset(s). Pass --assets-dest');
    expect(list(out)).toEqual(['main.jsbundle']);
  });
});
