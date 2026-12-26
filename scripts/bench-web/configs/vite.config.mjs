import react from '@vitejs/plugin-react';
import { settings, TARGET } from './settings.mjs';

const { root, entries, html, library, out, cache, minify, sourcemap, port } = settings;
export default {
  root,
  logLevel: 'warn',
  cacheDir: cache ?? `${out}-cache`,
  publicDir: false,
  plugins: library ? [] : [react()],
  build: {
    outDir: out,
    emptyOutDir: true,
    target: TARGET,
    sourcemap,
    minify,
    // The others write every image to a file, too.
    assetsInlineLimit: 0,
    reportCompressedSize: false,
    chunkSizeWarningLimit: Infinity,
    ...(library && { lib: { entry: entries, formats: ['es'] } }),
    rolldownOptions: {
      checks: { moduleLevelDirective: false },
      ...(html || library ? {} : { input: entries, output: { entryFileNames: '[name].js' } }),
    },
  },
  server: { host: '127.0.0.1', port, strictPort: true, open: false },
};
