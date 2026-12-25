/**
 * What a development server never gives out: environment files, keys and certificates, the
 * settings of package managers, which can hold access tokens, the repository and the
 * configuration of zntc. `src/server/access.zig` holds the same list for the native server.
 */
export const PRIVATE_NAMES: Record<'whole' | 'start' | 'end', string[]> = {
  whole: ['.env', '.envrc', '.git', '.npmrc', '.yarnrc.yml'],
  start: ['.env.', 'zntc.config.', 'zntc.workspace.'],
  end: ['.pem', '.key', '.crt'],
};

/**
 * Whether a path leads to something that must stay on this machine.
 *
 * @internal For the servers of `@zntc/core` and `@zntc/react-native`.
 */
export function isPrivatePath(path: string): boolean {
  // Windows also opens a file as `name:stream`, and ignores dots and spaces at its end.
  return path
    .toLowerCase()
    .split(/[/\\:]/)
    .map((segment) => segment.replace(/[. ]+$/, ''))
    .some(
      (name) =>
        PRIVATE_NAMES.whole.includes(name) ||
        PRIVATE_NAMES.start.some((start) => name.startsWith(start)) ||
        PRIVATE_NAMES.end.some((end) => name.endsWith(end)),
    );
}
