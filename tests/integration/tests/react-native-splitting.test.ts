import { afterEach, describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { readdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { build, buildSync, close, init } from '../../../packages/core/index';
import { ZNTC_BIN, ZNTC_JS_CLI, createFixture } from './helpers';

// React Native 는 파일 하나만 불러온다. 나뉜 빌드는 실행되지 않는 파일을 조용히 만들었다.
const files = {
  'package.json': '{"type":"module"}',
  'entry.js': "console.log('entry'); import('./lazy.js').then((m) => console.log(m.default()));",
  'lazy.js': "console.log('lazy runs'); export default () => 'called';",
};
const reason = /React Native loads one file.*works without it.*format iife/s;

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

describe('splitting on React Native', () => {
  for (const [cli, command] of [
    ['native CLI', [ZNTC_BIN]],
    ['npm CLI', ['node', ZNTC_JS_CLI]],
  ] as const) {
    test(`${cli}: says why it stops`, async () => {
      const fixture = await createFixture(files);
      cleanup = fixture.cleanup;
      const run = (...args: string[]) =>
        spawnSync(command[0]!, [...command.slice(1), '--bundle', 'entry.js', ...args], {
          cwd: fixture.dir,
          encoding: 'utf8',
        });
      for (const args of [
        ['--platform=react-native'],
        ['--platform=react-native', '--format=esm'],
        ['--platform=react-native', '--format=cjs'],
        ['--rn-version=0.85'],
      ]) {
        const result = run(...args, '--splitting', '--outdir', 'out');
        expect(result.status, args.join(' ')).not.toBe(0);
        expect(result.stderr, args.join(' ')).toMatch(reason);
        expect(result.stderr).not.toContain('InvalidArgs');
        expect(readdirSync(fixture.dir)).not.toContain('out');
      }
      expect(run('--platform=react-native', '-o', 'one.cjs').status).toBe(0);
      const one = spawnSync('node', [join(fixture.dir, 'one.cjs')], { encoding: 'utf8' });
      expect(one.stdout).toBe('entry\nlazy runs\ncalled\n');
      // 라이브러리의 파일과, 앱이 직접 불러오는 파일은 나뉘어 나온다.
      const several = ['--platform=react-native', '--splitting', '--outdir'];
      expect(run(...several, 'files', '--preserve-modules').status).toBe(0);
      expect(readdirSync(join(fixture.dir, 'files'))).toContain('lazy.js');
      expect(run(...several, 'chunks', '--format=iife').status).toBe(0);
      const lazy = readdirSync(join(fixture.dir, 'chunks')).filter((file) => /^lazy-/.test(file));
      expect(lazy).toHaveLength(1);
    }, 30_000);
  }

  test('config file and API: say why they stop', async () => {
    const fixture = await createFixture({
      ...files,
      'zntc.config.json': '{"platform":"react-native","splitting":true,"outdir":"out"}',
    });
    cleanup = fixture.cleanup;
    const configured = spawnSync('node', [ZNTC_JS_CLI, '--bundle', 'entry.js'], {
      cwd: fixture.dir,
      encoding: 'utf8',
    });
    expect(configured.status).not.toBe(0);
    expect(configured.stderr).toMatch(reason);

    await init();
    try {
      const options = {
        entryPoints: [join(fixture.dir, 'entry.js')],
        platform: 'react-native',
        splitting: true,
        outdir: join(fixture.dir, 'out'),
        write: false,
      } as const;
      await expect(build(options)).rejects.toThrow(reason);
      expect(() => buildSync(options)).toThrow(reason);
      expect((await build({ ...options, format: 'iife' })).errors).toEqual([]);
      expect((await build({ ...options, devMode: true })).errors).toEqual([]);
    } finally {
      close();
    }
  });

  test('works as iife with a loader of the app', async () => {
    const fixture = await createFixture({
      ...files,
      'entry.js': `globalThis.__zntc_load_chunk = (file) => Promise.resolve().then(() => globalThis.loadFile(file)); ${files['entry.js']}`,
    });
    cleanup = fixture.cleanup;
    const args = ['--platform=react-native', '--format=iife', '--splitting', '--outdir', 'out'];
    const built = spawnSync(ZNTC_BIN, ['--bundle', 'entry.js', ...args], {
      cwd: fixture.dir,
      encoding: 'utf8',
    });
    expect(built.status, built.stderr).toBe(0);
    writeFileSync(
      join(fixture.dir, 'app.cjs'),
      `const vm = require('node:vm'), fs = require('node:fs');
       globalThis.loadFile = (file) => vm.runInThisContext(fs.readFileSync(__dirname + '/out/' + file, 'utf8'));
       for (const file of fs.readdirSync(__dirname + '/out')) if (file.startsWith('chunk-')) loadFile(file);
       loadFile('entry.js');`,
    );
    const app = spawnSync('node', [join(fixture.dir, 'app.cjs')], { encoding: 'utf8' });
    expect(app.stdout, app.stderr).toBe('entry\nlazy runs\ncalled\n');
  });
});
