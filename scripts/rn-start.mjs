#!/usr/bin/env node
// Builds a React Native app for development and for release and runs both bundles up to the first
// screen, without a device: scripts/rn-start/host.js stands for the native side. See docs/TESTING.md.
import { spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { parseArgs } from 'node:util';
import vm from 'node:vm';

const here = dirname(fileURLToPath(import.meta.url));
const { values: args } = parseArgs({
  options: {
    app: { type: 'string', default: join(here, '../examples/react-native-bare') },
    entry: { type: 'string', default: 'index.js' },
    name: { type: 'string' },
    packages: { type: 'string', default: join(here, '../packages') },
    addon: { type: 'string' },
    hermes: { type: 'string' },
    // The child process that runs one bundle in the engine of Node.js.
    run: { type: 'string' },
  },
});
const host = join(here, 'rn-start/host.js');

if (args.run) {
  const context = vm.createContext({
    print: (text) => console.log(text),
    setTimeout: (run, ms) => void setTimeout(run, ms),
  });
  for (const file of [
    join(args.run, 'app.js'),
    host,
    join(args.run, 'bundle.js'),
    join(args.run, 'start.js'),
  ])
    vm.runInContext(readFileSync(file, 'utf8'), context, { filename: file });
} else {
  process.exitCode = (await check()) ? 0 : 1;
}

async function check() {
  const app = resolve(args.app);
  const load = (name) => import(pathToFileURL(resolve(args.packages, name, 'dist/index.js')).href);
  const { init } = await load('core');
  init(args.addon && resolve(args.addon));
  const { bundleRn } = await load('react-native');
  const version = createRequire(join(app, 'package.json'))('react-native/package.json').version;
  const name = args.name ?? JSON.parse(readFileSync(join(app, 'app.json'), 'utf8')).name;
  const [major, minor, patch] = version.split('.').map((part) => Number.parseInt(part, 10));
  const dir = mkdtempSync(join(tmpdir(), 'zntc-rn-start-'));
  let ok = true;
  try {
    writeFileSync(
      join(dir, 'app.js'),
      `globalThis.REACT_NATIVE_VERSION = ${JSON.stringify({ major, minor, patch, prerelease: null })};\n`,
    );
    writeFileSync(join(dir, 'start.js'), `START_APP(${JSON.stringify(name)});\n`);
    for (const dev of [true, false]) {
      const { outputFiles, errors } = await bundleRn({
        entry: args.entry,
        projectRoot: app,
        rnPlatform: 'ios',
        dev,
        // What an Xcode or Gradle build with Hermes asks for.
        minify: false,
        sourcemap: false,
        override: { write: false },
      });
      if (errors?.length) throw new Error(errors[0].text ?? JSON.stringify(errors[0]));
      writeFileSync(
        join(dir, 'bundle.js'),
        outputFiles.find(({ path }) => !path.endsWith('.map')).text,
      );
      const [program, list] = args.hermes
        ? [
            resolve(args.hermes),
            ['app.js', host, 'bundle.js', 'start.js'].map((file) => resolve(dir, file)),
          ]
        : [process.execPath, [fileURLToPath(import.meta.url), '--run', dir]];
      const { stdout, stderr, error } = spawnSync(program, list, {
        encoding: 'utf8',
        timeout: 120_000,
      });
      const printed = `${stdout ?? ''}${stderr ?? ''}`;
      const good = !error && /^DRAWN \[\{/m.test(printed) && !/^ERROR /m.test(printed);
      ok &&= good;
      console.log(
        `React Native ${version}, ${dev ? '개발' : '릴리스'}: ${good ? '첫 화면을 그렸다' : '실패'}`,
      );
      if (!good)
        console.log(
          String(error ?? printed)
            .split('\n')
            .slice(0, 12)
            .join('\n'),
        );
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
  return ok;
}
