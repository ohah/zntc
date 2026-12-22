import {
  type Dirent,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  realpathSync,
  rmSync,
  symlinkSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, parse, relative, resolve } from 'node:path';

import { isInside } from './style/dependencies.ts';

const PREFIX = 'zntc-postcss-';

interface PrivateCopy {
  /** Temporary directory that stands for the root of the file system. */
  base: string;
  /** Root of the file system the application is on. */
  top: string;
  /** Real path of the application. */
  original: string;
}

// By the root of the copied application. Removed on exit, SIGINT and SIGTERM.
const copies = new Map<string, PrivateCopy>();
let cleanupRegistered = false;

function registerCleanup(): void {
  if (cleanupRegistered) return;
  cleanupRegistered = true;
  const cleanupAll = (): void => {
    for (const root of Array.from(copies.keys())) cleanupPostcssTempRoot(root);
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

/**
 * Create an empty directory for a copy of the application at `root`, below the
 * same parent directories as the original. Everything else in those directories
 * is a link, so `../` and packages installed above the application are found.
 *
 * The caller must never write to a path outside the returned directory: it may
 * lead to an original.
 */
export function createPrivateCopyRoot(root: string, phase: string): string {
  // Tools report real paths, which must be recognized as part of this copy.
  const base = mkdtempSync(join(realpathSync(tmpdir()), `${PREFIX}${phase}-`));
  const original = realpathSync(root);
  const { root: top } = parse(original);
  const copyRoot = join(base, relative(top, original));
  copies.set(copyRoot, { base, top, original });
  registerCleanup();
  mkdirSync(copyRoot, { recursive: true });
  linkSurroundings(copyRoot);
  return copyRoot;
}

/** Link what has appeared around the application since the last call. */
export function linkSurroundings(copyRoot: string): void {
  const copy = copies.get(copyRoot);
  if (!copy) return;
  const temporary = dirname(copy.base);
  let around = copyRoot;
  for (let dir = copy.original; dir !== copy.top; dir = dirname(dir)) {
    const parent = dirname(dir);
    around = dirname(around);
    const known = new Set(readdirSync(around));
    for (const entry of listDirectory(parent)) {
      if (known.has(entry.name)) continue;
      // Other private copies are not part of anybody's sources.
      if (parent === temporary && entry.name.startsWith(PREFIX)) continue;
      link(join(parent, entry.name), join(around, entry.name), entry.isDirectory());
    }
  }
}

/**
 * Make `dir` the last place where packages are looked for. Installed packages,
 * including those above the application, must win over it.
 */
export function linkFallbackPackages(copyRoot: string, dir: string): void {
  const copy = copies.get(copyRoot);
  if (copy && existsSync(dir)) link(dir, join(copy.base, 'node_modules'), true);
}

/** Tells the bundler which sources it finds in the private copy instead. */
export interface SourceCopy {
  originals: string[];
  root: string;
}

/** The configuration may spell the application's root as given or as it really is. */
export function describePrivateCopy(root: string, copyRoot: string): SourceCopy {
  return { originals: [...new Set([resolve(root), realpathSync(root)])], root: copyRoot };
}

/** Original of a path that leaves the private copy through its surroundings. */
export function leavePrivateCopy(copyRoot: string, path: string): string {
  const copy = copies.get(copyRoot);
  if (!copy || isInside(copyRoot, path) || !isInside(copy.base, path)) return path;
  return join(copy.top, relative(copy.base, path));
}

export function cleanupPostcssTempRoot(copyRoot: string): void {
  const base = copies.get(copyRoot)?.base ?? copyRoot;
  copies.delete(copyRoot);
  rmSync(base, { recursive: true, force: true });
}

// A parent directory may be off limits even though the application is not.
function listDirectory(dir: string): Dirent[] {
  try {
    return readdirSync(dir, { withFileTypes: true });
  } catch {
    return [];
  }
}

function link(target: string, path: string, isDirectory: boolean): void {
  try {
    // Windows allows everybody to create junctions, but not other links.
    symlinkSync(target, path, isDirectory ? 'junction' : undefined);
  } catch (err) {
    const code = (err as NodeJS.ErrnoException).code;
    if (code !== 'EEXIST' && code !== 'EPERM') throw err;
  }
}
