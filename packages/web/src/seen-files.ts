import { type BigIntStats, type Dirent, readdirSync, statSync } from 'node:fs';

import { entryPathIn } from './entry-path.ts';

export const stats = (path: string): BigIntStats | undefined => {
  try {
    return statSync(path, { bigint: true, throwIfNoEntry: false });
  } catch {
    return undefined;
  }
};

// What lies below a directory is looked at by name, so only its identity matters.
export const version = (path: string): string | null => {
  const stat = stats(path);
  if (!stat) return null;
  return stat.isDirectory() ? `${stat.ino}` : [stat.ino, stat.size, stat.mtimeNs].join('/');
};

/** Whether `path` is a file written at `time` or later: who read it since then may have the old text. */
export const writtenSince = (path: string, time: number): boolean => {
  const stat = stats(path);
  return stat !== undefined && !stat.isDirectory() && Number(stat.ctimeMs) >= time;
};

export const isGeneratedDirName = (name: string): boolean =>
  name === 'node_modules' || name === '.git' || name.startsWith('.zntc-');

/**
 * The files of a directory as the server saw them last. An event of the system only says
 * that something happened to a file. That can be before the watcher began, because macOS
 * reports late, and the file can be gone again, like one an editor writes in order to save.
 */
export class SeenFiles {
  readonly #root: string;
  readonly #ignored: readonly string[];
  readonly #versions = new Map<string, string>();
  readonly #first: ReadonlySet<string>;

  /**
   * Has to run before anything else reads the files, or a change in between would be lost.
   * Where that is not possible, `since` is the time when reading began: the files written
   * after it count as changed.
   */
  constructor(root: string, ignored: readonly string[], since: number = Infinity) {
    this.#root = root;
    this.#ignored = ignored;
    this.#first = new Set(this.allChanged());
    if (since !== Infinity) {
      for (const path of this.#first) if (writtenSince(path, since)) this.#versions.delete(path);
    }
  }

  /** Looks at every file. Finds what nobody reported, because no watcher ran or it was busy. */
  allChanged(): string[] {
    const found: string[] = [];
    const unseen = new Set(this.#versions.keys());
    const visit = (dir: string): void => {
      const pathOf = entryPathIn(dir);
      for (const entry of list(dir)) {
        if (isGeneratedDirName(entry.name)) continue;
        const path = pathOf(entry.name);
        if (this.#ignored.includes(path)) continue;
        unseen.delete(path);
        if (this.changed(path)) found.push(path);
        if (entry.isDirectory()) visit(path);
      }
    };
    visit(this.#root);
    // Check only paths the walk missed, such as descendants of a deleted folder.
    // Some can still exist, e.g. a file first reported through a symbolic link.
    for (const path of unseen) if (this.changed(path)) found.push(path);
    return found;
  }

  /** Whether `path` is new, gone or different since the last call for it. */
  changed(path: string): boolean {
    const current = version(path) ?? undefined;
    if (current === this.#versions.get(path)) return false;
    if (current === undefined) this.#versions.delete(path);
    else this.#versions.set(path, current);
    return true;
  }

  wasThereAtFirst(path: string): boolean {
    return this.#first.has(path);
  }
}

function list(dir: string): Dirent[] {
  try {
    return readdirSync(dir, { withFileTypes: true });
  } catch {
    return [];
  }
}
