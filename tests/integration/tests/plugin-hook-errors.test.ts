import { afterAll, beforeAll, describe, expect, spyOn, test } from 'bun:test';
import { existsSync, mkdtempSync, readdirSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { runZntcInDir } from './helpers';
import {
  build,
  buildAppSync,
  buildSync,
  vitePlugin,
  watch,
  type BuildOptions,
  type BuildResult,
  type WatchRebuildEvent,
  type ZntcPlugin,
} from '../../../packages/core/index';

// A hook that throws has not done its work. Its build must not end as if it had.

const MESSAGE = 'broken on purpose';
const FILES = {
  'index.html': '<!doctype html><script type="module" src="./main.js"></script>',
  'main.js': 'import("./page.js").then((page) => console.log(page.text));\n',
  'page.js': 'export const text = "one";\nexport function shown() { return text; }\n',
};
/** Hooks of the Rollup form, and the method that registers the same hook in a plugin of ZNTC. */
const HOOKS = {
  buildStart: 'onBuildStart',
  resolveId: 'onResolve',
  load: 'onLoad',
  transform: 'onTransform',
  renderChunk: 'onRenderChunk',
  generateBundle: 'onGenerateBundle',
  buildEnd: 'onBuildEnd',
  closeBundle: 'onCloseBundle',
} as const;
type Hook = keyof typeof HOOKS;
const hooks = Object.keys(HOOKS) as Hook[];
const withoutFilter = ['buildStart', 'generateBundle', 'buildEnd', 'closeBundle'];

let root: string;
let broken = true;
beforeAll(() => {
  root = realpathSync(mkdtempSync(join(tmpdir(), 'zntc-hook-errors-')));
});
afterAll(() => rmSync(root, { recursive: true, force: true }));

function project(): string {
  const dir = mkdtempSync(join(root, 'app-'));
  for (const [name, text] of Object.entries(FILES)) writeFileSync(join(dir, name), text);
  return dir;
}

function plugin(hook: Hook, form: 'zntc' | 'vite', timing: 'sync' | 'async'): ZntcPlugin {
  const fail = () => {
    if (broken) throw new Error(MESSAGE);
  };
  const failLater = async () => {
    await Promise.resolve();
    fail();
  };
  const callback = timing === 'sync' ? fail : failLater;
  if (form === 'vite') return vitePlugin({ name: 'broken', [hook]: callback });
  return {
    name: 'broken',
    setup(api) {
      const register = api[HOOKS[hook]] as (...args: unknown[]) => void;
      if (withoutFilter.includes(hook)) register(callback);
      else register({ filter: /page/ }, callback);
    },
  };
}

const optionsOf = (dir: string, plugins: ZntcPlugin[]): BuildOptions => ({
  entryPoints: [join(dir, 'main.js')],
  outdir: join(dir, 'out'),
  format: 'esm',
  splitting: true,
  chunkNames: 'page-[hash]',
  plugins,
});
const written = (dir: string) =>
  existsSync(join(dir, 'out')) ? readdirSync(join(dir, 'out')) : [];

function expectFailure(result: BuildResult, hook: string, dir: string) {
  const [error, ...others] = result.errors;
  expect(error?.text).toContain(`Plugin "broken" failed in ${hook}: ${MESSAGE}`);
  expect(error.stack).toContain('plugin-hook-errors.test');
  expect(others).toEqual([]);
  // Where the plugin threw is in the stack. It is no place in a source file.
  const importedAt = hook === 'resolveId' || hook === 'resolveContext' ? 1 : undefined;
  expect(error.location?.line).toBe(importedAt);
  expect(result.hasErrors).toBe(true);
  // This hook runs when everything is written.
  if (hook !== 'closeBundle') expect(written(dir)).toEqual([]);
}

describe('a plugin hook that throws fails the build', () => {
  for (const form of ['zntc', 'vite'] as const) {
    for (const hook of hooks) {
      for (const timing of ['sync', 'async'] as const) {
        test(`build(): ${hook}, ${form} plugin, ${timing}`, async () => {
          const dir = project();
          const result = await build(optionsOf(dir, [plugin(hook, form, timing)]));
          expectFailure(result, hook, dir);
        });
      }

      test(`buildSync(): ${hook}, ${form} plugin`, () => {
        const dir = project();
        expectFailure(buildSync(optionsOf(dir, [plugin(hook, form, 'sync')])), hook, dir);
      });

      test(`buildAppSync(): ${hook}, ${form} plugin`, () => {
        const dir = project();
        const run = () =>
          buildAppSync({
            root: dir,
            outdir: join(dir, 'out'),
            plugins: [plugin(hook, form, 'sync')],
          });
        // It throws what other errors of a page throw, unless the page has been written already.
        if (hook === 'closeBundle') return expectFailure(run(), hook, dir);
        expect(run).toThrow(`Plugin "broken" failed in ${hook}: ${MESSAGE}`);
        expect(run).toThrow(/\n    at .*plugin-hook-errors\.test/);
        expect(written(dir)).toEqual([]);
      });

      test(`watch(): ${hook}, ${form} plugin, goes on when it works again`, async () => {
        const dir = project();
        const printed = spyOn(console, 'error').mockImplementation(() => {});
        const events: WatchRebuildEvent[] = [];
        let wake = () => {};
        const next = async () => {
          while (events.length === 0) await new Promise<void>((resolve) => (wake = resolve));
          return events.shift()!;
        };
        const take = (event: object) => {
          events.push(event as WatchRebuildEvent);
          wake();
        };
        broken = true;
        const handle = watch({
          ...optionsOf(dir, [plugin(hook, form, 'async')]),
          onReady: take,
          onRebuild: take,
        });
        const text = `Plugin "broken" failed in ${hook}: ${MESSAGE}`;
        const atEnd = hook === 'closeBundle';
        const expectEvent = async (failed: boolean) => {
          const event = await next();
          if (atEnd) {
            // Only called after the event.
            for (let i = 0; i < 100 && failed && !printed.mock.calls.length; i++)
              await Bun.sleep(10);
            expect(printed.mock.calls.length).toBe(failed ? 1 : 0);
            if (failed) expect(printed.mock.calls[0][0]).toStartWith(`${text}\n    at `);
            printed.mockClear();
          } else if (failed) {
            expect(event.errors?.map((error) => error.message)).toEqual([
              expect.stringContaining(text),
            ]);
            expect(event.errors?.[0].stack).toContain('plugin-hook-errors.test');
            expect(event.error).toContain(text);
          } else {
            expect(event.errors ?? []).toEqual([]);
          }
          return event;
        };
        try {
          await expectEvent(true);
          if (!atEnd) expect(written(dir)).toEqual([]);
          broken = false;
          writeFileSync(join(dir, 'main.js'), `${FILES['main.js']}// repaired\n`);
          await expectEvent(false);
          expect(written(dir).length).toBeGreaterThan(1);
          // After a build that failed before it read a file, too, the other files stay followed.
          // The imports of a file that did not change are not resolved again.
          const edited = hook === 'resolveId' ? 'main.js' : 'page.js';
          broken = true;
          writeFileSync(join(dir, edited), `${FILES[edited]}// two\n`);
          await expectEvent(true);
          broken = false;
          writeFileSync(join(dir, edited), `${FILES[edited]}// three\n`);
          await expectEvent(false);
        } finally {
          broken = true;
          handle.stop();
          printed.mockRestore();
        }
      }, 30000);
    }
  }
});

test('the zntc command names the plugin and where it threw, and fails', async () => {
  const dir = project();
  const config = `export default { plugins: [{ name: 'broken', setup(api) {
    api.onRenderChunk({ filter: /.*/ }, function render() { throw new Error('${MESSAGE}'); });
  } }] };`;
  writeFileSync(join(dir, 'zntc.config.js'), config);
  for (const args of [
    ['--bundle', 'main.js', '-o', 'out/main.js', '--format=cjs'],
    ['build', '--outdir', 'out'],
  ]) {
    const { exitCode, stderr } = await runZntcInDir(dir, args, { bin: 'js' });
    expect(exitCode, stderr).toBe(1);
    expect(stderr).toMatch(
      new RegExp(
        `Plugin "broken" failed in renderChunk: ${MESSAGE}\\n    at render .*zntc\\.config`,
      ),
    );
    expect(written(dir)).toEqual([]);
  }
}, 30000);

describe('other functions that a build calls', () => {
  const failing = (): never => {
    throw new Error(MESSAGE);
  };

  test('manualChunks', async () => {
    for (const run of [build, buildSync]) {
      const dir = project();
      const result = await run({ ...optionsOf(dir, []), manualChunks: failing });
      expect(result.errors.map((error) => error.text)).toEqual([
        expect.stringMatching(new RegExp(`^manualChunks failed: ${MESSAGE} \\(.*\\.js\\)$`)),
      ]);
      expect(result.errors[0].stack).toContain('plugin-hook-errors.test');
      expect(written(dir)).toEqual([]);
    }
  });

  test('onAstFunction and onResolveContext', async () => {
    const register = {
      astFunction: 'onAstFunction',
      resolveContext: 'onResolveContext',
    } as const;
    for (const run of [build, buildSync]) {
      for (const hook of ['astFunction', 'resolveContext'] as const) {
        const dir = project();
        if (hook === 'resolveContext') {
          writeFileSync(join(dir, 'main.js'), 'console.log(require.context("./", false, /page/));');
        }
        const own: ZntcPlugin = {
          name: 'broken',
          setup: (api) =>
            api[register[hook]]({ filter: hook === 'astFunction' ? /page/ : /.*/ }, failing),
        };
        expectFailure(await run(optionsOf(dir, [own])), hook, dir);
      }
    }
  });

  test('the rest of the plugins hears of the end, and every form of output is held back', async () => {
    for (const options of [
      {},
      { splitting: false },
      { splitting: false, preserveModules: true },
      { splitting: false, format: 'iife', globalName: 'app' },
      { splitting: false, platform: 'react-native' },
      { splitting: false, devMode: true },
    ] as Partial<BuildOptions>[]) {
      const dir = project();
      const heard: string[] = [];
      const listener = vitePlugin({
        name: 'listener',
        generateBundle: () => void heard.push('generateBundle'),
        buildEnd: (error) => void heard.push(`buildEnd ${error?.message.slice(0, 32)}`),
      });
      const plugins = [plugin('renderChunk', 'vite', 'sync'), listener];
      const result = await build({ ...optionsOf(dir, plugins), ...options });
      expectFailure(result, 'renderChunk', dir);
      expect(result.outputFiles.every((file) => file.contents.length === 0)).toBe(true);
      expect(heard).toEqual(['buildEnd Plugin "broken" failed in render']);
    }
  });
});
