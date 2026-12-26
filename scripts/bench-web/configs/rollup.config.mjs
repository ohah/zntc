import commonjs from '@rollup/plugin-commonjs';
import json from '@rollup/plugin-json';
import { nodeResolve } from '@rollup/plugin-node-resolve';
import replace from '@rollup/plugin-replace';
import esbuild, { minify as minifier } from 'rollup-plugin-esbuild';
import { images, styles, workers } from './plugins.mjs';
import { define, settings, TARGET } from './settings.mjs';

const { entries, worker, library, out, minify, sourcemap } = settings;
export default {
  input: entries,
  onwarn(warning, warn) {
    if (warning.code !== 'MODULE_LEVEL_DIRECTIVE' && warning.code !== 'SOURCEMAP_ERROR')
      warn(warning);
  },
  plugins: [
    ...(library ? [] : [styles({ minify }), images()]),
    ...(worker ? [workers()] : []),
    nodeResolve({ browser: !library, extensions: ['.tsx', '.ts', '.jsx', '.mjs', '.js', '.json'] }),
    commonjs(),
    json(),
    replace({ values: define, preventAssignment: true }),
    // It resolves relative imports itself, before node-resolve can apply "browser" of a package.
    {
      ...esbuild({ target: TARGET, jsx: 'automatic', sourceMap: sourcemap }),
      resolveId: undefined,
    },
    ...(minify ? [minifier({ target: TARGET, legalComments: 'none' })] : []),
  ],
  output: { dir: out, format: 'esm', sourcemap },
};
