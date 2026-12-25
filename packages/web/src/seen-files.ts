import { type Dirent, readdirSync } from 'node:fs';
import { join } from 'node:path';

import { isGeneratedDirName, version } from './external-inputs.ts';

/**
 * The files of the application as the server saw them last. An event of the system only says
 * that something happened to a file. That can be before the watcher began, because macOS
 * reports late, and the file can be gone again, like one an editor writes in order to save.
 */
export class SeenFiles {
  readonly #root: string;
  readonly #outdir: string;
  readonly #versions = new Map<string, string>();
  readonly #first: ReadonlySet<string>;

  /** Has to run before anything else reads the files, or a change in between would be lost. */
  constructor(root: string, outdir: string) {
    this.#root = root;
    this.#outdir = outdir;
    this.#first = new Set(this.allChanged());
  }

  /** Looks at every file. Finds what nobody reported because no watcher ran yet. */
  allChanged(): string[] {
    const found = Array.from(this.#versions.keys()).filter((path) => this.changed(path));
    const visit = (dir: string): void => {
      for (const entry of list(dir)) {
        const path = join(dir, entry.name);
        if (isGeneratedDirName(entry.name) || path === this.#outdir) continue;
        if (this.changed(path)) found.push(path);
        if (entry.isDirectory()) visit(path);
      }
    };
    visit(this.#root);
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
