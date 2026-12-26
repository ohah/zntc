import { pluginReact } from '@rsbuild/plugin-react';
import { mode, settings, TARGET } from './settings.mjs';

const { root, entries, pageFile, out, cache, minify, sourcemap, dev, port } = settings;
export default {
  root,
  mode,
  logLevel: 'warn',
  plugins: [pluginReact()],
  source: { entry: { index: entries.main } },
  html: { template: pageFile },
  performance: {
    printFileSize: false,
    buildCache: cache ? { cacheDirectory: cache } : false,
  },
  output: {
    distPath: { root: out },
    cleanDistPath: true,
    overrideBrowserslist: ['chrome 111'],
    sourceMap: dev ? undefined : { js: sourcemap && 'source-map', css: sourcemap },
    minify,
    // The others write every image to a file, too.
    dataUriLimit: 0,
    legalComments: 'none',
  },
  tools: { swc: { jsc: { target: TARGET } } },
  server: { host: '127.0.0.1', port, strictPort: true, open: false },
};
