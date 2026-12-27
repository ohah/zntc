import { isAbsolute, join, sep } from 'node:path';

/**
 * Paths for the entries returned by readdir. Each name is a single component.
 * Normalize the directory once, so a large folder needn't allocate the same
 * intermediate strings for every file. Keep join's handling of relative paths.
 */
export function entryPathIn(dir: string): (name: string) => string {
  if (!isAbsolute(dir)) return (name) => join(dir, name);
  const prefix = join(dir, sep);
  return (name) => prefix + name;
}
