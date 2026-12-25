import {
  afterAll,
  afterEach,
  beforeAll,
  beforeEach,
  describe,
  expect,
  mock,
  setDefaultTimeout,
  test,
} from 'bun:test';
import * as fs from 'node:fs';
import {
  mkdirSync,
  mkdtempSync,
  realpathSync,
  renameSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';

import { createExternalInputFilter, ExternalInputWatcher } from './external-inputs.ts';

// Events arrive late while the machine is busy with other tests.
setDefaultTimeout(20_000);

let base: string;
let root: string;
const put = (path: string, contents: string): string => {
  const file = join(base, path);
  mkdirSync(dirname(file), { recursive: true });
  writeFileSync(file, contents);
  return file;
};

beforeEach(() => {
  base = realpathSync(mkdtempSync(join(tmpdir(), 'zntc-external-')));
  root = join(base, 'app');
  mkdirSync(join(root, 'node_modules'), { recursive: true });
});

afterEach(() => {
  rmSync(base, { recursive: true, force: true });
});

describe('createExternalInputFilter', () => {
  test('keeps files outside the application, also behind a link', () => {
    const shared = put('shared/a.css', '');
    const inside = put('app/src/b.css', '');
    symlinkSync(join(base, 'shared'), join(root, 'src/linked'), 'dir');
    symlinkSync(join(base, 'shared'), join(root, 'node_modules/ui'), 'dir');
    const linked = join(root, 'src/linked/a.css');
    const installed = join(root, 'node_modules/ui/a.css');
    expect(createExternalInputFilter(root)([shared, inside, linked, installed])).toEqual(
      new Map([
        [shared, shared],
        [linked, shared],
        [installed, shared],
      ]),
    );
  });

  test('leaves out installed packages, wherever they are hoisted to', () => {
    const own = put('app/node_modules/lib/a.css', '');
    const hoisted = put('node_modules/lib/a.css', '');
    expect(createExternalInputFilter(root)([own, hoisted]).size).toBe(0);
  });

  test('keeps a file that does not exist yet', () => {
    const missing = join(base, 'shared/deep/later.css');
    expect(createExternalInputFilter(root)([missing])).toEqual(new Map([[missing, missing]]));
  });
});

describe('ExternalInputWatcher', () => {
  let changes: string[];
  let watcher: ExternalInputWatcher;
  const select = (paths: string[]) => createExternalInputFilter(root)(paths);
  const until = async (path: string): Promise<void> => {
    const deadline = Date.now() + 15_000;
    while (!changes.includes(path) && Date.now() < deadline) await Bun.sleep(20);
    expect(changes).toContain(path);
    changes.length = 0;
  };

  beforeEach(() => {
    changes = [];
    watcher = new ExternalInputWatcher({
      ignored: [root],
      onChange: (path) => changes.push(path),
      onError: (dir, error) => {
        throw new Error(`${dir}: ${error}`);
      },
    });
  });

  afterEach(() => {
    watcher.close();
  });

  test('reports a file by the path in use after it or its directory was replaced', async () => {
    const real = put('shared/ui/a.css', 'one');
    symlinkSync(join(base, 'shared/ui'), join(root, 'node_modules/ui'), 'dir');
    const used = join(root, 'node_modules/ui/a.css');
    watcher.update({ files: select([used]), dirs: new Map() });
    await Bun.sleep(100);

    renameSync(put('shared/ui/a.css.tmp', 'saved'), real);
    await until(used);
    put('shared/next/a.css', 'rebuilt');
    renameSync(join(base, 'shared/ui'), join(base, 'shared/previous'));
    renameSync(join(base, 'shared/next'), join(base, 'shared/ui'));
    await until(used);
    watcher.update({ files: select([used]), dirs: new Map() });
    put('shared/ui/a.css', 'edited again');
    await until(used);
  });

  test('waits for a missing directory and ignores neighbours', async () => {
    const later = join(base, 'shared/deep/later.css');
    const known = put('other/known.css', 'one');
    watcher.update({ files: select([later, known]), dirs: new Map() });
    await Bun.sleep(100);
    put('other/neighbour.css', 'x');
    await Bun.sleep(300);
    expect(changes).toEqual([]);
    put('shared/deep/later.css', 'now');
    await until(later);
  });

  test('reports everything below a directory except packages and the application', async () => {
    watcher.update({ files: new Map(), dirs: select([base]) });
    put('ui/button.tsx', 'one');
    await until(join(base, 'ui/button.tsx'));
    await Bun.sleep(300);
    changes.length = 0;
    put('app/src/main.js', 'x');
    put('ui/node_modules/lib/index.js', 'x');
    await Bun.sleep(300);
    expect(changes.filter((path) => /main\.js|node_modules|\/app/.test(path))).toEqual([]);
  });
});

describe('ExternalInputWatcher without events', () => {
  const original = { ...fs };
  let changes: string[];
  let watcher: ExternalInputWatcher;
  const select = (paths: string[]) => createExternalInputFilter(root)(paths);
  /** What is reported from now until the watcher has looked at all inputs. */
  const reported = async (count: number): Promise<string[]> => {
    changes.length = 0;
    const deadline = Date.now() + 15_000;
    while (changes.length < count && Date.now() < deadline) await Bun.sleep(20);
    if (count === 0) await Bun.sleep(1500);
    return Array.from(new Set(changes)).sort();
  };

  // A busy system drops events, and none come before its watcher has started.
  beforeAll(() => {
    const silent = { close() {}, once() {} };
    void mock.module('node:fs', () => ({ ...original, watch: () => silent }));
  });
  afterAll(() => void mock.module('node:fs', () => original));

  beforeEach(() => {
    changes = [];
    watcher = new ExternalInputWatcher({
      ignored: [root],
      onChange: (path) => changes.push(path),
      onError: (dir, error) => {
        throw new Error(`${dir}: ${error}`);
      },
    });
  });
  afterEach(() => watcher.close());

  test('finds files that were saved, replaced, removed or created', async () => {
    const file = put('shared/a.css', 'one');
    const later = join(base, 'shared/deep/later.css');
    watcher.update({ files: select([file, later]), dirs: new Map() });
    expect(await reported(0)).toEqual([]);
    put('shared/a.css', 'saved');
    expect(await reported(1)).toEqual([file]);
    renameSync(put('shared/a.css.tmp', 'again'), file);
    expect(await reported(1)).toEqual([file]);
    put('shared/deep/later.css', 'now');
    expect(await reported(1)).toEqual([later]);
    rmSync(file);
    expect(await reported(1)).toEqual([file]);
  });

  test('finds what changed below a directory, but not in the application or in packages', async () => {
    const button = put('ui/button.tsx', 'one');
    const main = put('app/src/main.js', 'one');
    const packaged = put('ui/node_modules/lib/index.js', 'one');
    watcher.update({ files: new Map(), dirs: select([base]) });
    expect(await reported(0)).toEqual([]);
    for (const path of [main, packaged, button]) writeFileSync(path, 'saved');
    expect(await reported(1)).toEqual([button]);
  });

  test('a file that was written after reading began counts as changed', async () => {
    const before = put('shared/before.css', 'one');
    const button = put('ui/button.tsx', 'one');
    await Bun.sleep(20);
    const since = Date.now();
    const during = put('shared/during.css', 'one');
    const input = put('ui/input.tsx', 'one');
    watcher.update({ files: select([before, during]), dirs: select([join(base, 'ui')]) }, since);
    expect(button).not.toBe(input);
    expect(await reported(2)).toEqual([during, input]);
    expect(await reported(0)).toEqual([]);
  });

  test('looks at nothing after it was closed', async () => {
    const file = put('shared/a.css', 'one');
    watcher.update({ files: select([file]), dirs: new Map() });
    watcher.close();
    watcher.update({ files: select([file]), dirs: new Map() });
    put('shared/a.css', 'saved');
    expect(await reported(0)).toEqual([]);
  });
});
