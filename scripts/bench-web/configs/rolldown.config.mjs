import { styles, workers } from './plugins.mjs';
import { define, settings, TARGET } from './settings.mjs';

const { root, entries, worker, library, out, minify, sourcemap } = settings;
export default {
  cwd: root,
  input: entries,
  platform: library ? 'node' : 'browser',
  logLevel: 'warn',
  checks: { moduleLevelDirective: false },
  // Without this it reads all of a package that only re-exports. Others do that by default.
  experimental: { lazyBarrel: true },
  transform: { target: TARGET, define },
  moduleTypes: { '.svg': 'asset', '.png': 'asset' },
  plugins: library ? [] : [styles({ minify }), ...(worker ? [workers()] : [])],
  output: { dir: out, format: 'esm', minify, sourcemap, comments: { legal: false } },
};
