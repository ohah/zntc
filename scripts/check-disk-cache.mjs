// Builds apps without the disk cache, with an empty one and with a full one. All three have to give
// the same bundle and source map. See "디스크 캐시 비교" in docs/TESTING.md.
//
//   node scripts/check-disk-cache.mjs [--app <React Native app> ...] [--packages <folder with node_modules>]
//     [--addon <zntc.node>]
//
// The addon has to be built from a commit: with uncommitted changes the cache is off.

import { createHash } from 'node:crypto';
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { basename, dirname, join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { parseArgs } from 'node:util';

const repo = dirname(dirname(fileURLToPath(import.meta.url)));
const { values: options } = parseArgs({
  options: {
    app: { type: 'string', multiple: true },
    packages: { type: 'string', default: join(repo, 'tests/benchmark') },
    addon: { type: 'string' },
  },
});
const load = (name) => import(pathToFileURL(join(repo, 'packages', name, 'dist/index.js')));
const core = await load('core');
core.init(options.addon && resolve(options.addon));
const work = mkdtempSync(join(tmpdir(), 'zntc-disk-cache-'));
process.on('exit', () => rmSync(work, { recursive: true, force: true }));

function digest(result) {
  if (result.errors?.length) throw new Error(result.errors[0].text ?? String(result.errors[0]));
  const hash = createHash('sha256');
  for (const file of result.outputFiles.toSorted((a, b) => (a.path < b.path ? -1 : 1)))
    hash.update(basename(file.path)).update(file.contents ?? file.text);
  return hash.digest('hex').slice(0, 12);
}

let builds = 0;
const problems = [];
async function check(name, build) {
  const cacheDir = join(work, `cache-${builds++}`);
  const cache = { diskCache: true, cacheDir };
  const hashes = [];
  for (const options of [{}, cache, cache]) hashes.push(digest(await build(options)));
  const files = existsSync(cacheDir) ? readdirSync(cacheDir, { recursive: true }).length : 0;
  rmSync(cacheDir, { recursive: true, force: true });
  if (!files) throw new Error('The cache stays empty. Build the addon from a commit.');
  const same = hashes.every((hash) => hash === hashes[0]);
  console.log(`${same ? 'same ' : 'OTHER'}  ${name}  ${same ? hashes[0] : hashes.join(' ')}`);
  if (!same) problems.push(name);
}

const names = [
  'axios',
  'cheerio',
  'd3',
  'date-fns',
  'drizzle-orm',
  'effect',
  'express',
  'graphql',
  'hono',
  'immer',
  'lodash-es',
  'mobx',
  'rxjs',
  'yaml',
  'zod',
].filter((name) => existsSync(join(options.packages, 'node_modules', name)));
const optionSets = {
  minified: { minify: true, format: 'esm' },
  es5: { target: 'es5', format: 'cjs' },
  'es2017 minified': { target: 'es2017', minify: true, format: 'esm' },
  development: { devMode: true, format: 'esm' },
};
if (names.length) {
  const dir = join(work, 'packages');
  mkdirSync(dir);
  symlinkSync(resolve(options.packages, 'node_modules'), join(dir, 'node_modules'), 'junction');
  for (const name of names) {
    const entry = join(dir, `${name}.ts`);
    writeFileSync(
      entry,
      `import * as all from '${name}';\nenum Kind { A = 1, B = A * 2 }\nconsole.log(Object.keys(all).length, Kind.B);\n`,
    );
    for (const [set, more] of Object.entries(optionSets))
      await check(`${name}, ${set}`, (cache) =>
        core.build({
          entryPoints: [entry],
          platform: 'node',
          write: false,
          logLevel: 'silent',
          sourcemap: true,
          ...more,
          ...cache,
        }),
      );
  }
} else console.log(`No packages in ${options.packages}: install them there or use --packages.`);

const bare = join(repo, 'examples/react-native-bare');
const apps = options.app ?? (existsSync(join(bare, 'node_modules/react-native')) ? [bare] : []);
if (!apps.length)
  console.log('No React Native app: install examples/react-native-bare or use --app.');
const { bundleRn } = apps.length ? await load('react-native') : {};
for (const app of apps) {
  for (const dev of [false, true])
    for (const minify of dev ? [false] : [false, true])
      await check(
        `${basename(app)}, ${dev ? 'development' : 'release'}${minify ? ' minified' : ''}`,
        (cache) => {
          process.chdir(app);
          return bundleRn({
            entry: 'index.js',
            projectRoot: resolve(app),
            rnPlatform: 'ios',
            dev,
            sourcemap: true,
            outfile: join(work, 'unused.js'),
            override: { logLevel: 'silent', minify, ...cache },
          });
        },
      );
}
if (problems.length) {
  console.error(`\n${problems.length} of ${builds} builds differ with the disk cache.`);
  process.exit(1);
}
console.log(
  `\n${builds} builds, each the same without the cache, with an empty one and with a full one.`,
);
process.exit(0);
