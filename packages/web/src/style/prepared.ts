import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, isAbsolute, join, parse, relative, resolve } from 'node:path';

import { isInside } from './dependencies.ts';

const PREFIX = 'zntc-styles-';

const all = new Set<PreparedStyles>();
let cleanupRegistered = false;

function registerCleanup(): void {
  if (cleanupRegistered) return;
  cleanupRegistered = true;
  const cleanupAll = (): void => {
    for (const styles of all) styles.dispose();
  };
  process.once('exit', cleanupAll);
  process.once('SIGINT', () => {
    cleanupAll();
    process.exit(130);
  });
  process.once('SIGTERM', () => {
    cleanupAll();
    process.exit(143);
  });
}

/** What the bundler has to know to find the results. */
export interface PreparedStylesPlace {
  base: string;
  /** The root of the file system the application is on, for which `base` stands. */
  top: string;
  root: string;
  /** Other names of the application, such as one through a link. */
  aliases: string[];
  /** Whether plain CSS of the application has results as well. */
  plainCss: boolean;
}

/**
 * What is made of stylesheets, in a temporary directory of its own. Sources are read where they
 * are, and nothing is written next to them.
 *
 * A result has the name of a file beside its source, `look.css` for `look.scss`, and lies at the
 * same path below the temporary directory. The bundler uses that name for everything but reading
 * the contents. Names of files of the application begin with its root as it was given.
 */
export class PreparedStyles {
  readonly base: string;
  readonly #top: string;
  readonly #root: string;
  readonly #realRoot: string;
  readonly #names = new Map<string, readonly string[]>();
  readonly #owner = new Map<string, string>();

  constructor(root: string, phase: string) {
    this.#root = resolve(root);
    this.#realRoot = realpathSync(root);
    this.#top = parse(this.#realRoot).root;
    this.base = mkdtempSync(join(realpathSync(tmpdir()), `${PREFIX}${phase}-`));
    all.add(this);
    registerCleanup();
  }

  describe(plainCss: boolean): PreparedStylesPlace {
    const aliases = this.#root === this.#realRoot ? [] : [this.#root];
    return { base: this.base, top: this.#top, root: this.#realRoot, aliases, plainCss };
  }

  /** Where the contents of the file `name` are, if there are any. */
  place(name: string): string {
    const real = isInside(this.#root, name)
      ? join(this.#realRoot, relative(this.#root, name))
      : name;
    const path = relative(this.#top, real);
    if (isAbsolute(path)) throw new Error(`${name} is on another drive than the app`);
    return join(this.base, path);
  }

  /** The stylesheets that have results. */
  sources(): string[] {
    return [...this.#names.keys()];
  }

  has(source: string): boolean {
    return this.#names.has(source);
  }

  /** The files made of `source`. */
  names(source: string): readonly string[] {
    return this.#names.get(source) ?? [];
  }

  read(name: string): Buffer | null {
    const place = this.place(name);
    return existsSync(place) ? readFileSync(place) : null;
  }

  /** Replace what was made of `source` by `files`. */
  replace(source: string, files: ReadonlyMap<string, string>): void {
    // A new card.module.css can already have written the names previously used by
    // card.module.scss. Processing Sass second must leave the new results in place.
    for (const name of this.names(source)) {
      if (files.has(name) || this.#owner.get(name) !== source) continue;
      rmSync(this.place(name), { force: true });
      this.#owner.delete(name);
    }
    this.#names.set(source, [...files.keys()]);
    for (const [name, contents] of files) {
      this.write(name, contents);
      this.#owner.set(name, source);
    }
  }

  write(name: string, contents: string | Buffer): void {
    const place = this.place(name);
    const bytes = Buffer.from(contents);
    // The bundler watches these. Writing the same contents again would start a build.
    if (this.read(name)?.equals(bytes)) return;
    mkdirSync(dirname(place), { recursive: true });
    writeFileSync(place, bytes);
  }

  drop(source: string): void {
    this.replace(source, new Map());
    this.#names.delete(source);
  }

  dispose(): void {
    all.delete(this);
    rmSync(this.base, { recursive: true, force: true });
  }
}
