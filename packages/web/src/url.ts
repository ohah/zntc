import { sep } from 'node:path';

/**
 * A file name as part of a URL in HTML, CSS or a message. `src/util/url_path.zig` escapes the
 * same characters, and addresses from both sides are compared.
 */
export function encodePath(name: string): string {
  return name
    .split(sep)
    .join('/')
    .replace(/[^\w.~/@+,;=!$*()[\]-]+/g, (text) => encodeURIComponent(text).replaceAll("'", '%27'));
}

/** dev server / postcss / inject 공통 — base + rel path concat URL helper. */
export function joinUrl(base: string | undefined, rel: string): string {
  return `${base ?? ''}${encodePath(rel)}`;
}
