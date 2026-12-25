// Who may read what from the server. A website in the browser of the developer can reach it as
// well as the app. The checks are the ones that apps already work with: the React Native CLI
// looks at the Origin, and Metro serves registered assets only.

/**
 * Whether a website sent the request. Apps, emulators and tunnels come without an Origin,
 * and the DevTools have one of their own.
 */
export function isForeignOrigin(origin: string | undefined, ownHost: string): boolean {
  if (origin === undefined || origin === 'devtools://devtools') return false;
  if (!URL.canParse(origin)) return true;
  const { protocol, hostname } = new URL(origin);
  if (protocol !== 'http:' && protocol !== 'https:') return true;
  return !['localhost', '127.0.0.1', '[::1]', ownHost].includes(hostname);
}

/**
 * Whether a path leads to something that must stay on this machine, even with a registered
 * extension. `packages/core/bin/serve-access.mjs` holds the same list for web apps.
 */
export function isPrivatePath(path: string): boolean {
  // Windows also opens a file as `name:stream`, and ignores dots and spaces at its end.
  return path
    .split(/[/\\:]/)
    .map((segment) => segment.replace(/[. ]+$/, ''))
    .some((name) =>
      /^\.env$|^\.git$|^(?:\.env|zntc\.config|zntc\.workspace)\.|\.(?:pem|key|crt)$/i.test(name),
    );
}
