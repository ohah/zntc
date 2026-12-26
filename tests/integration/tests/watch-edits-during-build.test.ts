import { afterAll, afterEach, beforeAll, describe, expect, test } from 'bun:test';
import { readFileSync, realpathSync, unlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import {
  close,
  init,
  watch,
  type BuildOptions,
  type WatchRebuildEvent,
} from '../../../packages/core/index';
import { createFixture } from './helpers';

// The watcher learns which files to follow from a build. One that was saved after the build had
// read it, but before it was followed, looked like the file that had been read.

describe('watch() and files that are saved while a build runs', () => {
  let stop: (() => Promise<void>) | undefined;
  beforeAll(() => init(process.env.ZNTC_NAPI_PATH));
  afterAll(() => close());
  afterEach(async () => {
    await stop?.();
    stop = undefined;
  });

  /** The first time `late` is loaded, its importer has been read. `save` runs then. */
  async function start(
    files: Record<string, string>,
    late: RegExp,
    save: (dir: string) => void,
    options: Partial<BuildOptions> = {},
  ) {
    const fixture = await createFixture(files);
    const dir = realpathSync(fixture.dir);
    const ready = Promise.withResolvers<unknown>();
    const events: WatchRebuildEvent[] = [];
    let saved = false;
    const handle = watch({
      entryPoints: [join(dir, 'main.js')],
      format: 'iife',
      outfile: join(dir, 'out/out.js'),
      plugins: [
        {
          name: 'save-meanwhile',
          setup(build) {
            build.onLoad({ filter: late }, () => {
              if (!saved) save(dir);
              saved = true;
              return null;
            });
          },
        },
      ],
      ...options,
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
      async until(text: string) {
        const deadline = Date.now() + 10_000;
        while (!output().includes(text) && Date.now() < deadline) await Bun.sleep(20);
        expect(output()).toContain(text);
      },
    };
  }

  test('the first build', async () => {
    const app = await start(
      { 'main.js': "import './late.js'; console.log('OLD');", 'late.js': "console.log('late');" },
      /late\.js$/,
      (dir) => writeFileSync(join(dir, 'main.js'), "import './late.js'; console.log('NEW');"),
    );
    await app.until('NEW');
    // That was one change, and nothing else counts as one.
    await Bun.sleep(500);
    expect(app.events.map((event) => event.success)).toEqual([true]);
  });

  test('a file that a later build reads for the first time', async () => {
    const app = await start(
      {
        'main.js': "console.log('main');",
        'added.js': "import './late.js'; console.log('OLD');",
        'late.js': "console.log('late');",
      },
      /late\.js$/,
      (dir) => writeFileSync(join(dir, 'added.js'), "import './late.js'; console.log('NEW');"),
    );
    writeFileSync(join(app.dir, 'main.js'), "import './added.js'; console.log('main');");
    await app.until('NEW');
  });

  test('a file is deleted, and another one takes its place', async () => {
    const files = {
      'main.js': "import './part'; import './late.js'; console.log('main');",
      'part.js': "console.log('OLD');",
      'part/index.js': "console.log('NEW');",
      'late.js': "console.log('late');",
    };
    const remove = (dir: string) => unlinkSync(join(dir, 'part.js'));
    const first = await start(files, /late\.js$/, remove);
    await first.until('NEW');
    expect(first.output()).not.toContain('OLD');
    await stop?.();

    const later = await start({ ...files, 'main.js': "console.log('main');" }, /late\.js$/, remove);
    writeFileSync(join(later.dir, 'main.js'), files['main.js']);
    await later.until('NEW');
  });

  test('files that were saved before are no change', async () => {
    const app = await start(
      { 'main.js': "import './late.js'; console.log('OLD');", 'late.js': "console.log('late');" },
      /late\.js$/,
      () => {},
    );
    await Bun.sleep(600);
    expect(app.events).toEqual([]);
  });
});
