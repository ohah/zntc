import { type FSWatcher, realpathSync, statSync, watch } from 'node:fs';
import { basename, dirname, join, relative, sep } from 'node:path';

import { isInside } from './style/dependencies.ts';

/** Inputs outside the application, by the path the application uses → real path. */
export interface ExternalInputs {
  files: ReadonlyMap<string, string>;
  dirs: ReadonlyMap<string, string>;
}

const stats = (path: string) => {
  try {
    return statSync(path, { bigint: true, throwIfNoEntry: false });
  } catch {
    return undefined;
  }
};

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

// What lies below a directory is reported by name, so only its identity matters.
export const version = (path: string): string | null => {
  const stat = stats(path);
  if (!stat) return null;
  return stat.isDirectory() ? `${stat.ino}` : [stat.ino, stat.size, stat.mtimeNs].join('/');
};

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
 */
export class ExternalInputWatcher {
  readonly #options: ExternalInputWatcherOptions;
  readonly #ignored: string[];
  readonly #watchers = new Map<string, FSWatcher | null>();
  readonly #versions = new Map<string, string | null>();
  #inputs: ExternalInputs = { files: new Map(), dirs: new Map() };

  constructor(options: ExternalInputWatcherOptions) {
    this.#options = options;
    this.#ignored = options.ignored.map(resolveLinks);
  }

  update(inputs: ExternalInputs): void {
    this.#inputs = inputs;
    const files = new Set(inputs.files.values());
    const all = new Set([...files, ...inputs.dirs.values()]);
    for (const path of this.#versions.keys()) if (!all.has(path)) this.#versions.delete(path);
    for (const path of all) {
      if (!this.#versions.has(path)) this.#versions.set(path, version(path));
    }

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
    for (const watcher of this.#watchers.values()) watcher?.close();
    this.#watchers.clear();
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
    if (this.#ignored.some((dir) => isInside(dir, changed))) return;
    const { files, dirs } = this.#inputs;
    const inputs = [...files, ...dirs];
    // Watch a directory that has just appeared before looking at its files.
    if (inputs.some(([, real]) => real !== changed && isInside(changed, real))) {
      this.update(this.#inputs);
    }

    // The system also reports neighbours and edits made before the watch began.
    const edited = new Set<string>();
    for (const real of new Set(inputs.map(([, path]) => path))) {
      if (!isInside(changed, real)) continue;
      const current = version(real);
      if (current === this.#versions.get(real)) continue;
      this.#versions.set(real, current);
      edited.add(real);
    }
    for (const [path, real] of inputs) if (edited.has(real)) this.#options.onChange(path);

    for (const [path, real] of dirs) {
      if (changed === real || !isInside(real, changed)) continue;
      const rel = relative(real, changed);
      if (!rel.split(sep).some(isGeneratedDirName)) this.#options.onChange(join(path, rel));
    }
  }
}

export const isGeneratedDirName = (name: string): boolean =>
  name === 'node_modules' || name === '.git' || name.startsWith('.zntc-');
