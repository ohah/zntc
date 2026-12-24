// Build errors as text, for the terminal and for the error screen of the app.

import type { BuildResult, WatchErrorEntry } from '@zntc/core';
import { formatErrorPlace } from '@zntc/server';

/** One error per line as `file:line:column: message`, the shape the watcher reports. */
export function formatBuildErrors(errors: ReadonlyArray<WatchErrorEntry>): string {
  return errors
    .map(({ file, line, column, message }) =>
      file ? `${formatErrorPlace(file, line, column)}: ${message}` : message,
    )
    .join('\n');
}

/** The errors of a one-off build, in the shape of a watch event. */
export function buildResultErrors(result: BuildResult): WatchErrorEntry[] {
  return result.errors.map((error) => {
    // Set for an import that could not be resolved.
    const { specifier } = error as { specifier?: string };
    return {
      file: error.location?.file ?? '',
      line: error.location?.line,
      column: error.location?.column,
      message: specifier ? `${error.text} (${specifier})` : error.text,
    };
  });
}
