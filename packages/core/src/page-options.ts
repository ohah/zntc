// Each says what happens instead.
const ESM = 'the scripts of a page are always ES modules';
const BROWSER = 'a page is always built for a browser';
const FILES = 'a page has several files with names of their own, --outdir says where they go';
const JOINED = 'the scripts of a page are always joined';

type DecidedByPage =
  | 'entryPoints'
  | 'format'
  | 'globalName'
  | 'globals'
  | 'outfile'
  | 'output'
  | 'outputExports'
  | 'platform'
  | 'preserveModules'
  | 'preserveModulesRoot'
  | 'rnVersion'
  | 'scopeHoist'
  | 'write';

/** Options of a bundle that an HTML page decides itself, why, and the value that says the same. */
const DECIDED_BY_PAGE: Readonly<Record<DecidedByPage, readonly [reason: string, same?: unknown]>> =
  {
    entryPoints: ['the scripts that the page names are the entries'],
    format: [ESM, 'esm'],
    outputExports: [ESM],
    globalName: [ESM],
    globals: [ESM],
    platform: [BROWSER, 'browser'],
    rnVersion: [BROWSER],
    outfile: [FILES],
    output: [FILES],
    preserveModules: [JOINED],
    preserveModulesRoot: [JOINED],
    // Without it every script would go on importing source files.
    scopeHoist: [JOINED, true],
    write: ['a page is always written', true],
  };

type Development =
  | 'collectModuleCodes'
  | 'devMode'
  | 'emitDiskSourcemap'
  | 'lazyCompilation'
  | 'lazyForceParse'
  | 'onReady'
  | 'onRebuild'
  | 'reactRefresh'
  | 'skipInitialOutput'
  | 'watchDelay'
  | 'watchExclude'
  | 'watchFolders'
  | 'watchInclude';

/** Options for a page that is being worked on. A finished one ignores them in a shared config. */
export const DEVELOPMENT_OPTIONS: readonly Development[] = [
  'collectModuleCodes',
  'devMode',
  'emitDiskSourcemap',
  'lazyCompilation',
  'lazyForceParse',
  'onReady',
  'onRebuild',
  'reactRefresh',
  'skipInitialOutput',
  'watchDelay',
  'watchExclude',
  'watchFolders',
  'watchInclude',
];

/** What the options of a page leave out from those of a bundle. */
export type NotForPage = DecidedByPage | Development;

/** `same` is the value that the page has anyway. */
const isUnset = (value: unknown, same: unknown): boolean =>
  value === undefined ||
  value === null ||
  value === same ||
  (value === false && same !== true) ||
  (typeof value === 'object' && Object.keys(value).length === 0);

/** The options that ask for something else than the page decides, and what it decides. */
function against(options: Readonly<Record<string, unknown>>): [name: string, reason: string][] {
  return Object.entries(DECIDED_BY_PAGE)
    .filter(([name, [, same]]) => !isUnset(options[name], same))
    .map(([name, [reason]]) => [name, reason]);
}

/** Why options cannot be used for an HTML page, one line for each. */
export function refusedPageOptions(options: Readonly<Record<string, unknown>>): string[] {
  return against(options).map(
    ([name, reason]) => `'${name}' cannot be set for an HTML page: ${reason}`,
  );
}

/** One config serves several commands. What the page decides itself is left out, and `warn` hears why. */
export function configForPage<T extends Readonly<Record<string, unknown>>>(
  config: T,
  warn: (message: string) => void,
): T {
  const rest: Record<string, unknown> = { ...config };
  for (const [name, reason] of against(config)) {
    delete rest[name];
    warn(`'${name}' of the config has no effect on an HTML page: ${reason}`);
  }
  return rest as T;
}
