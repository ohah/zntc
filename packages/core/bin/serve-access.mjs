/**
 * Who may read what from the development server.
 *
 * The browser of the developer can reach the server, and so can every website shown in
 * it. `src/server/access.zig` holds the same rules for the native server.
 */

import { realpathSync } from 'node:fs';
import { isIPv4 } from 'node:net';
import { sep } from 'node:path';

/**
 * @typedef {(name: string) => string | null | undefined} Header Reads a request header.
 * @typedef {{ own: string, extra: string[] }} Names What the server answers to, besides
 *   local names and IP addresses: the host it was started with, and `--allowed-hosts`.
 */

/** `a.example:80` and `[::1]:80` without the port and the brackets. */
function hostName(authority) {
  const match = /^(?:\[([\da-f:.]+)\]|([\w.-]+?)\.?)(?::\d*)?$/i.exec(authority ?? '');
  return match ? (match[1] ?? match[2]).toLowerCase() : null;
}

/** The host of an address such as `http://a.example:80/x`. */
function siteName(url) {
  // The caller sends an origin back in a header.
  const match = /^[a-z][\w+.-]*:\/\/([^/?#]*)[!-~]*$/i.exec(url);
  return match ? hostName(match[1]) : null;
}

// Only an address in brackets keeps its colons.
const isAddress = (name) => name.includes(':') || isIPv4(name);

const isLocal = (name) =>
  name === 'localhost' ||
  name.endsWith('.localhost') ||
  name === '::1' ||
  (name.startsWith('127.') && isIPv4(name));

/** `a.example` is that name alone, `.a.example` also every name below it. */
function isListed(name, names) {
  return [names.own, ...names.extra].some((raw) => {
    const entry = raw.toLowerCase();
    return name === entry.replace(/^\.+/, '') || (entry.startsWith('.') && name.endsWith(entry));
  });
}

/**
 * A website that points its own name at this machine still sends that name. Nobody can do
 * that with an address.
 */
function allowsHost(host, names) {
  const name = hostName(host);
  return name !== null && (isLocal(name) || isAddress(name) || isListed(name, names));
}

/**
 * Stricter than `allowsHost`, because a website can also live at a bare address. Any port
 * of the host that was asked is fine.
 */
function allowsPage(url, host, names) {
  const name = siteName(url);
  if (name === null) return false;
  if (isLocal(name) || isListed(name, names)) return true;
  return allowsHost(host, names) && name === hostName(host);
}

const forbidden = (reason) => `403 Forbidden\n${reason}\n`;

/**
 * Why a request must not be served, or null.
 *
 * Any page may send a request, but its scripts cannot read the response without CORS
 * headers. That does not hold for sockets, which have no such check, nor for classic
 * scripts: the page runs them and can then read the modules they register.
 *
 * @param {Header} header
 * @param {Names} names
 */
export function refuseRequest(header, names, isSocket = false) {
  const host = header('host');
  if (!allowsHost(host, names)) {
    const name = hostName(host);
    return forbidden(
      `This server does not answer to the host "${name ?? ''}".\n` +
        `To allow it, start the server with --allowed-hosts=${name ?? '<host>'} (server.allowedHosts in zntc.config).`,
    );
  }
  if (!isSocket && header('sec-fetch-dest') !== 'script') return null;
  // Only requests for other origins always carry Origin.
  const page =
    header('origin') ??
    (header('sec-fetch-site') === 'cross-site' ? (header('referer') ?? '') : null);
  if (page === null || allowsPage(page, host, names)) return null;
  const site = siteName(page);
  return forbidden(
    `Pages of ${site ?? 'other websites'} may not use this server.\n` +
      `To allow them, start the server with --allowed-hosts=${site ?? '<host of the page>'} (server.allowedHosts in zntc.config).`,
  );
}

/**
 * Lets the page that sent the request read the response, if it is one of ours.
 *
 * @param {Header} header
 * @param {Names} names
 */
export function corsHeaders(header, names) {
  const origin = header('origin');
  return origin && allowsPage(origin, header('host'), names)
    ? { Vary: 'Origin', 'Access-Control-Allow-Origin': origin }
    : { Vary: 'Origin' };
}

export const PRIVATE_FILE = forbidden(
  'Environment files, keys, certificates, package manager settings, .git and the\n' +
    'configuration of zntc are never served, nor are links that lead out of the served\n' +
    'directory.',
);

/**
 * The name that a path stands for, or null when it is malformed. An escaped separator or
 * zero byte stays as it is: no name has one, and it must not turn into a part of the path.
 */
export function decodePath(path) {
  try {
    // The separator of split() is captured, so every second part is such an escape.
    const parts = path.split(/(%(?:00|2f|5c))/i);
    return parts.map((part, i) => (i % 2 === 0 ? decodeURIComponent(part) : part)).join('');
  } catch {
    return null;
  }
}

/** What follows the start of a path that stands for `prefix`, as it was sent. */
export function restAfter(path, prefix) {
  let end = prefix.length;
  while (end < path.length && decodePath(path.slice(0, end)) !== prefix) end++;
  return path.slice(end);
}

/**
 * Whether a path leads to something that must stay on this machine: environment files,
 * keys and certificates, the settings of package managers, which can hold access tokens,
 * the repository and the configuration of zntc.
 */
export function isPrivatePath(path) {
  // Windows also opens a file as `name:stream`, and ignores dots and spaces at its end.
  return path
    .split(/[/\\:]/)
    .map((segment) => segment.replace(/[. ]+$/, ''))
    .some((name) =>
      /^\.(?:env|envrc|git|npmrc|yarnrc\.yml)$|^(?:\.env|zntc\.config|zntc\.workspace)\.|\.(?:pem|key|crt)$/i.test(
        name,
      ),
    );
}

/**
 * Whether a server for `root` may give out the existing `file`, which was requested as
 * `path`. A link cannot hide what it leads to.
 */
export function isSharedFile(root, file, path) {
  // Unlike the default, the native variant also returns the case a name has on disk.
  const base = realpathSync.native(root);
  const real = realpathSync.native(file);
  const prefix = base.endsWith(sep) ? base : base + sep;
  if (real.startsWith(prefix)) return !isPrivatePath(real.slice(prefix.length));
  // Package managers link packages from elsewhere.
  return path.split('/').includes('node_modules') && !isPrivatePath(real);
}
