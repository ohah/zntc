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
import { dirname, isAbsolute, join, parse, relative, resolve, sep } from 'node:path';

import { isInside } from './style/dependencies.ts';

const PREFIX = 'zntc-postcss-';

// What is made of stylesheets around the application. The bundler knows these names.
const PREPARED_DIR = '.zntc-prepared';
export const PREPARED_CSS = '.zntc.css';
export const PREPARED_MODULE = '.zntc.js';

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
  /** Temporary directory around the copy, and the root of the file system it stands for. */
  base: string;
  top: string;
}

/** The configuration may spell the application's root as given or as it really is. */
export function describePrivateCopy(root: string, copyRoot: string): SourceCopy {
  const { base, top, original } = copies.get(copyRoot)!;
  return { originals: [...new Set([resolve(root), original])], root: copyRoot, base, top };
}

function nameOriginals(message: string): string {
  const cwd = process.cwd();
  let named = message;
  for (const [root, { base, top, original }] of copies) {
    named = named
      .replaceAll(root, original)
      // Sass names files as seen from the current directory.
      .replaceAll(relative(cwd, root), relative(cwd, original))
      .replaceAll(join(base, PREPARED_DIR) + sep, top)
      .replace(/(\.(?:css|scss|sass))\.zntc\.(?:css|js)\b/g, '$1')
      .replaceAll(base + sep, top);
  }
  return named;
}

/** Let an error, or the result of a build with its errors, name the files of the user. */
export function blameOriginals<T>(value: T): T {
  if (copies.size === 0 || typeof value !== 'object' || value === null) return value;
  const fields = value as Record<string, unknown>;
  for (const key of ['message', 'stack', 'text', 'file', 'error', 'outputError']) {
    const text = fields[key];
    if (typeof text !== 'string') continue;
    try {
      fields[key] = nameOriginals(text);
    } catch {
      // An error class may offer the text for reading only.
    }
  }
  blameOriginals(fields['location']);
  if (Array.isArray(fields['errors'])) fields['errors'].forEach(blameOriginals);
  return value;
}

/** Original of a path that leaves the private copy through its surroundings. */
export function leavePrivateCopy(copyRoot: string, path: string): string {
  const copy = copies.get(copyRoot);
  if (!copy || isInside(copyRoot, path) || !isInside(copy.base, path)) return path;
  const prepared = join(copy.base, PREPARED_DIR);
  if (!isInside(prepared, path)) return join(copy.top, relative(copy.base, path));
  return join(copy.top, relative(prepared, path)).replace(/\.zntc\.(?:css|js)$/, '');
}

/** Original of any path in or around the private copy. */
export function originalPath(copyRoot: string, path: string): string {
  const copy = copies.get(copyRoot);
  if (copy && isInside(copyRoot, path)) return join(copy.original, relative(copyRoot, path));
  return leavePrivateCopy(copyRoot, path);
}

/** Path for what is made of `source`, a stylesheet around the application, without a suffix. */
export function preparedPath(copyRoot: string, source: string): string {
  const { base, top } = copies.get(copyRoot)!;
  const place = relative(top, source);
  if (isAbsolute(place)) throw new Error(`${source} is on another drive than the app`);
  return join(base, PREPARED_DIR, place);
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

export function link(target: string, path: string, isDirectory: boolean): void {
  try {
    // Windows allows everybody to create junctions, but not other links.
    symlinkSync(target, path, isDirectory ? 'junction' : undefined);
  } catch (err) {
    const code = (err as NodeJS.ErrnoException).code;
    if (code !== 'EEXIST' && code !== 'EPERM') throw err;
  }
}
