import { afterAll, afterEach, beforeAll, describe, expect, test } from 'bun:test';
import { existsSync, mkdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import {
  build,
  close,
  init,
  watch,
  type BuildOptions,
  type WatchRebuildEvent,
} from '../../../packages/core/index';
import { findFreePort, waitForServer } from '@zntc/test-helpers';
import { createFixture, ZNTC_BIN } from './helpers';

// An import finds the first of several names. A file with a name in front of the one it found can
// come later, and the answer has to be the one of a new build then.

const cases: Record<
  string,
  { files: Record<string, string>; added: string; options?: Partial<BuildOptions> }
> = {
  'another ending': {
    files: { 'main.js': "import './button';", 'button.js': "console.log('OLD');" },
    added: 'button.ts',
  },
  'a version for the platform': {
    files: { 'main.js': "import './ui/button';", 'ui/button.js': "console.log('OLD');" },
    added: 'ui/button.ios.js',
    options: {
      platform: 'react-native',
      resolveExtensions: ['.ios.js', '.native.js', '.js'],
    },
  },
  'a file next to a folder': {
    files: { 'main.js': "import './panel';", 'panel/index.js': "console.log('OLD');" },
    added: 'panel.js',
  },
  'a folder that did not exist': {
    files: {
      'main.js': "import '@/deep/button';",
      'tsconfig.json': '{"compilerOptions":{"paths":{"@/*":["./new/*","./old/*"]}}}',
      'old/deep/button.js': "console.log('OLD');",
    },
    added: 'new/deep/button.js',
  },
};

describe('watch() and files that come later', () => {
  let stop: (() => Promise<void>) | undefined;
  beforeAll(() => init(process.env.ZNTC_NAPI_PATH));
  afterAll(() => close());
  afterEach(async () => {
    await stop?.();
    stop = undefined;
  });

  async function start(files: Record<string, string>, options: Partial<BuildOptions> = {}) {
    const fixture = await createFixture(files);
    const dir = realpathSync(fixture.dir);
    const shared = { entryPoints: [join(dir, 'main.js')], format: 'iife', ...options } as const;
    const ready = Promise.withResolvers<unknown>();
    const events: WatchRebuildEvent[] = [];
    const handle = watch({
      ...shared,
      outfile: join(dir, 'out/out.js'),
      onReady: ready.resolve,
      onRebuild: (event) => events.push(event),
    });
    stop = async () => {
      handle.stop();
      await fixture.cleanup();
    };
    await ready.promise;
    const output = () => readFileSync(join(dir, 'out/out.js'), 'utf8');
    return {
      dir,
      events,
      output,
      async shows(text: string) {
        for (let i = 0; i < 250 && !output().includes(text); i++) await Bun.sleep(20);
        const { outputFiles } = await build({ ...shared, write: false });
        expect(output()).toBe(outputFiles[0]!.text);
        expect(output()).toContain(text);
      },
    };
  }

  test.each(Object.entries(cases))('%s', async (_, { files, added, options }) => {
    const app = await start(files, options);
    const path = join(app.dir, added);
    await app.shows('OLD');
    for (let i = 0; i < 2; i++) {
      mkdirSync(dirname(path), { recursive: true });
      writeFileSync(path, "console.log('NEW');");
      await app.shows('NEW');
      // When the folder is new, too, that is what the import missed.
      expect(app.events.at(-1)!.changed!.some((one) => `${path}/`.startsWith(`${one}/`))).toBe(
        true,
      );
      rmSync(path);
      await app.shows('OLD');
    }
  });

  test('an import of a later save looks for them, too', async () => {
    const app = await start({ 'main.js': "console.log('first');", 'a.js': "console.log('OLD');" });
    writeFileSync(join(app.dir, 'main.js'), "import './a';");
    await app.shows('OLD');
    writeFileSync(join(app.dir, 'a.ts'), "console.log('NEW');");
    await app.shows('NEW');
  });

  // The command line and its dev server wait for changes in ways of their own.
  test('the command line', async () => {
    const { files, added } = cases['another ending']!;
    const fixture = await createFixture(files);
    const out = join(fixture.dir, 'out.js');
    const entry = join(fixture.dir, 'main.js');
    const proc = Bun.spawn([ZNTC_BIN, 'bundle', entry, '--watch', '-o', out], {
      stdout: 'ignore',
      stderr: 'ignore',
    });
    stop = async () => {
      proc.kill();
      await proc.exited;
      await fixture.cleanup();
    };
    const shows = async (text: string) => {
      const output = () => (existsSync(out) ? readFileSync(out, 'utf8') : '');
      for (let i = 0; i < 250 && !output().includes(text); i++) await Bun.sleep(20);
      expect(output()).toContain(text);
      // The folder is read once more after the output is written.
      await Bun.sleep(100);
    };
    await shows('OLD');
    writeFileSync(join(fixture.dir, added), "console.log('NEW');");
    await shows('NEW');
    rmSync(join(fixture.dir, added));
    await shows('OLD');
  });

  test('the native dev server', async () => {
    const { files, added } = cases['another ending']!;
    const fixture = await createFixture(files);
    const port = await findFreePort();
    const entry = join(fixture.dir, 'main.js');
    const proc = Bun.spawn([ZNTC_BIN, '--serve', '--bundle', entry, '--port', String(port)], {
      cwd: fixture.dir,
      stdout: 'ignore',
      stderr: 'ignore',
    });
    const abort = new AbortController();
    stop = async () => {
      abort.abort();
      proc.kill();
      await proc.exited;
      await fixture.cleanup();
    };
    await waitForServer(port, { host: '127.0.0.1', path: '/bundle.js' });
    const { body } = await fetch(`http://127.0.0.1:${port}/sse/events`, { signal: abort.signal });
    let events = '';
    const reading = (async () => {
      for await (const chunk of body!) events += new TextDecoder().decode(chunk);
    })().catch(() => {});
    await Bun.sleep(500);
    writeFileSync(join(fixture.dir, added), "console.log('NEW');");
    for (let i = 0; i < 250 && !events.includes('bundle_build_done'); i++) await Bun.sleep(20);
    expect(events).toContain(added);
    expect(events).toContain('bundle_build_done');
    abort.abort();
    await reading;
  });

  test('other new files are no reason to build', async () => {
    const app = await start(cases['another ending']!.files);
    writeFileSync(join(app.dir, 'notes.txt'), 'notes');
    writeFileSync(join(app.dir, 'button.css'), '.button {}');
    await Bun.sleep(600);
    expect(app.events).toEqual([]);
  });
});
