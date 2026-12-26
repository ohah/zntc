import { esbuildWorkers } from './plugins.mjs';
import { define, settings, TARGET } from './settings.mjs';

const { root, entries, worker, library, out, minify, sourcemap, dev } = settings;
export const options = {
  absWorkingDir: root,
  entryPoints: { ...entries, ...(worker && { 'sum.worker': worker }) },
  outdir: out,
  bundle: true,
  splitting: true,
  format: 'esm',
  platform: library ? 'node' : 'browser',
  target: TARGET,
  jsx: 'automatic',
  jsxDev: dev,
  loader: { '.svg': 'file', '.png': 'file' },
  legalComments: 'none',
  logLevel: 'error',
  minify,
  sourcemap,
  define,
  plugins: worker ? [esbuildWorkers] : [],
};
