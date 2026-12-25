import { type FSWatcher, realpathSync, watch } from 'node:fs';
import { basename, dirname, join, relative, sep } from 'node:path';

import { isGeneratedDirName, SeenFiles, stats, version, writtenSince } from './seen-files.ts';
import { isInside } from './style/dependencies.ts';

// The time between two looks at all inputs.
const LOOK_EVERY = 1000;

/** Inputs outside the application, by the path the application uses → real path. */
export interface ExternalInputs {
  files: ReadonlyMap<string, string>;
  dirs: ReadonlyMap<string, string>;
}

/** Real path of `path`, whose last parts may not exist yet. */
function resolveLinks(path: string): string {
  try {
    return realpathSync(path);
  } catch {
    const parent = dirname(path);
    return parent === path ? path : join(resolveLinks(parent), basename(path));
  }
}

/**
 * Select the inputs a recursive watcher on `root` never reports: files outside
 * it, and files inside it that are only links to such a file. Installed packages
 * are left out, but a workspace package linked into node_modules is not one.
 */
export function createExternalInputFilter(
  root: string,
): (paths: Iterable<string>) => Map<string, string> {
  const realRoot = resolveLinks(root);
  // Resolving thousands of scanned files again after every edit would be slow.
  const resolved = new Map<string, string>();
  return (paths) => {
    const external = new Map<string, string>();
    for (const path of paths) {
      const real = resolved.get(path) ?? resolveLinks(path);
      if (stats(real)) resolved.set(path, real);
      if (isInside(realRoot, real) || real.split(sep).includes('node_modules')) continue;
      external.set(path, real);
    }
    return external;
  };
}

function nearestDirectory(path: string): string {
  let dir = path;
  while (!stats(dir)?.isDirectory() && dirname(dir) !== dir) dir = dirname(dir);
  return dir;
}

export interface ExternalInputWatcherOptions {
  /** Directories another watcher covers, or that only hold our own output. */
  ignored: readonly string[];
  /** Called with the path the application uses. */
  onChange: (path: string) => void;
  onError: (dir: string, error: unknown) => void;
}

/**
 * Watches directories rather than files: editors replace a file when saving, and
 * a missing input can still appear. A missing directory is awaited in the nearest
 * one that exists.
 *
 * The system drops events when it is busy, and reports none until its watcher has really
 * started. So this looks at all inputs from time to time, too. What both find counts once.
 */
export class ExternalInputWatcher {
  readonly #options: ExternalInputWatcherOptions;
  readonly #ignored: string[];
  readonly #watchers = new Map<string, FSWatcher | null>();
  // Undefined for a file that was written while the application read its inputs.
  readonly #versions = new Map<string, string | null | undefined>();
  readonly #trees = new Map<string, SeenFiles>();
  #inputs: ExternalInputs = { files: new Map(), dirs: new Map() };
  #timer: ReturnType<typeof setTimeout> | undefined;
  #closed = false;

  constructor(options: ExternalInputWatcherOptions) {
    this.#options = options;
    this.#ignored = options.ignored.map(resolveLinks);
  }

  /** `since` is the time when the application began to read these inputs. */
  update(inputs: ExternalInputs, since: number = Infinity): void {
    if (this.#closed) return;
    this.#inputs = inputs;
    const files = new Set(inputs.files.values());
    const dirs = new Set(inputs.dirs.values());
    const all = new Set([...files, ...dirs]);
    for (const path of this.#versions.keys()) if (!all.has(path)) this.#versions.delete(path);
    for (const dir of this.#trees.keys()) if (!dirs.has(dir)) this.#trees.delete(dir);
    let added = false;
    for (const path of all) {
      if (this.#versions.has(path)) continue;
      this.#versions.set(path, writtenSince(path, since) ? undefined : version(path));
      added = true;
    }
    for (const dir of dirs) {
      if (!this.#trees.has(dir)) this.#trees.set(dir, new SeenFiles(dir, this.#ignored, since));
    }
    if (all.size === 0) clearTimeout(this.#timer);
    else if (added) this.#lookIn(0);

    const trees = new Set(
      Array.from(inputs.dirs.values()).filter((dir) => stats(dir)?.isDirectory()),
    );
    const covered = (dir: string): boolean =>
      Array.from(trees).some((tree) => tree !== dir && isInside(tree, dir));
    const wanted = new Map<string, { dir: string; recursive: boolean }>();
    const want = (dir: string, recursive: boolean): void => {
      // A directory created again under the same name needs a new watcher.
      wanted.set([recursive, stats(dir)?.ino, dir].join(':'), { dir, recursive });
    };
    for (const tree of trees) if (!covered(tree)) want(tree, true);
    const single = new Set([
      ...Array.from(files, (path) => nearestDirectory(dirname(path))),
      ...Array.from(inputs.dirs.values())
        .filter((dir) => !trees.has(dir))
        .map(nearestDirectory),
    ]);
    // Only the parent reliably reports that a directory was removed or replaced.
    for (const dir of [...trees, ...single]) single.add(dirname(dir));
    for (const dir of single) if (!trees.has(dir) && !covered(dir)) want(dir, false);

    for (const [key, watcher] of this.#watchers) {
      if (wanted.has(key)) continue;
      watcher?.close();
      this.#watchers.delete(key);
    }
    for (const [key, { dir, recursive }] of wanted) {
      if (!this.#watchers.has(key)) this.#watchers.set(key, this.#watch(key, dir, recursive));
    }
  }

  close(): void {
    this.#closed = true;
    clearTimeout(this.#timer);
    for (const watcher of this.#watchers.values()) watcher?.close();
    this.#watchers.clear();
  }

  #lookIn(delay: number): void {
    clearTimeout(this.#timer);
    if (this.#closed) return;
    this.#timer = setTimeout(() => this.#look(), delay);
    this.#timer.unref();
  }

  #look(): void {
    const start = performance.now();
    const edited = this.#edited((real) => !this.#isIgnored(real));
    for (const [dir, seen] of this.#trees) {
      for (const path of seen.allChanged()) this.#reportBelow(dir, path);
    }
    // A directory that came or was replaced needs other watchers.
    if (edited) this.update(this.#inputs);
    // At most a twentieth of the time, however many files there are.
    this.#lookIn(Math.max(LOOK_EVERY, (performance.now() - start) * 20));
  }

  // A directory that cannot be watched keeps its entry, so it is reported once.
  #watch(key: string, dir: string, recursive: boolean): FSWatcher | null {
    const fail = (error: unknown): null => {
      this.#watchers.get(key)?.close();
      this.#watchers.set(key, null);
      this.#options.onError(dir, error);
      return null;
    };
    try {
      const watcher = watch(dir, { recursive }, (_event, name) => {
        // An event about the directory itself carries its own name, or none.
        if (name === null || name === basename(dir)) this.#handle(dir);
        if (name !== null) this.#handle(join(dir, name));
      });
      watcher.once('error', fail);
      return watcher;
    } catch (error) {
      return fail(error);
    }
  }

  #handle(changed: string): void {
    if (this.#isIgnored(changed)) return;
    const { files, dirs } = this.#inputs;
    // Watch a directory that has just appeared before looking at its files.
    if ([...files, ...dirs].some(([, real]) => real !== changed && isInside(changed, real))) {
      this.update(this.#inputs);
    }
    this.#edited((real) => isInside(changed, real));

    for (const [dir, seen] of this.#trees) {
      if (changed === dir || !isInside(dir, changed)) continue;
      if (relative(dir, changed).split(sep).some(isGeneratedDirName)) continue;
      if (seen.changed(changed)) this.#reportBelow(dir, changed);
    }
  }

  #isIgnored(path: string): boolean {
    return this.#ignored.some((dir) => isInside(dir, path));
  }

  /** Report the inputs in question that differ from what was seen last. */
  #edited(inQuestion: (real: string) => boolean): boolean {
    const edited = new Set<string>();
    for (const [real, seen] of this.#versions) {
      if (!inQuestion(real)) continue;
      const current = version(real);
      if (current === seen) continue;
      this.#versions.set(real, current);
      edited.add(real);
    }
    const { files, dirs } = this.#inputs;
    for (const [path, real] of [...files, ...dirs])
      if (edited.has(real)) this.#options.onChange(path);
    return edited.size > 0;
  }

  #reportBelow(dir: string, changed: string): void {
    for (const [path, real] of this.#inputs.dirs) {
      if (real === dir) this.#options.onChange(join(path, relative(dir, changed)));
    }
  }
}
