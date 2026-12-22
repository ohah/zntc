import { realpathSync } from 'node:fs';
import { isAbsolute, join, relative, sep } from 'node:path';

/** What a stylesheet read, besides itself, while it was processed. */
export interface StylesheetInputs {
  files: Set<string>;
  dirs: Set<string>;
}

/** Stylesheet path in the application → the inputs its output depends on. */
export type StylesheetGraph = Map<string, StylesheetInputs>;

/** Whether `path` is `dir` itself or below it. */
export function isInside(dir: string, path: string): boolean {
  const rel = relative(dir, path);
  return rel !== '..' && !rel.startsWith(`..${sep}`) && !isAbsolute(rel);
}

/** Stylesheets whose output may change when any of `changed` changes. */
export function findDependentStylesheets(
  graph: StylesheetGraph,
  changed: readonly string[],
): string[] {
  const dependents: string[] = [];
  for (const [stylesheet, { files, dirs }] of graph) {
    const stale = changed.some(
      (path) => files.has(path) || Array.from(dirs).some((dir) => isInside(dir, path)),
    );
    if (stale) dependents.push(stylesheet);
  }
  return dependents;
}

function realPaths(path: string): string[] {
  try {
    return [path, realpathSync(path)];
  } catch {
    return [path];
  }
}

/**
 * Express plugin-reported inputs as files the user edits.
 *
 * A pass over the private copy names files in that copy. Plugins that scan the
 * project also name our own earlier output. Treating either as user input would
 * forbid the next update or build from replacing it. `restoreOutside` does the
 * same for files that a plugin reached around the copy.
 */
export function toApplicationInputs(
  graph: StylesheetGraph,
  root: string,
  copyRoot: string,
  outdir: string,
  restoreOutside: (path: string) => string = (path) => path,
): StylesheetGraph {
  // Resolved links differ in spelling (/var and /private/var on macOS).
  const bases = [...realPaths(copyRoot), ...realPaths(root)];
  const restore = (path: string): string => {
    const base = bases.find((dir) => isInside(dir, path));
    return base ? join(root, relative(base, path)) : restoreOutside(path);
  };
  // An output directory around the application does not make its sources output.
  const outputs = isInside(outdir, root) ? [] : realPaths(outdir);
  const inputs = (paths: ReadonlySet<string>): Set<string> =>
    new Set(
      Array.from(paths, restore).filter((path) => !outputs.some((dir) => isInside(dir, path))),
    );
  return new Map(
    Array.from(graph, ([stylesheet, { files, dirs }]) => [
      restore(stylesheet),
      { files: inputs(files), dirs: inputs(dirs) },
    ]),
  );
}
