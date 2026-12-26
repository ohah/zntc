// Bun leaves `new Worker(new URL(...))` as it is, so the worker is one more entry here.
import { readFile } from 'node:fs/promises';
import { settings } from './settings.mjs';

const { root, html, worker, out, minify, sourcemap } = settings;
const result = await Bun.build({
  root,
  entrypoints: [html, worker],
  outdir: out,
  target: 'browser',
  splitting: true,
  minify,
  sourcemap: sourcemap ? 'linked' : 'none',
  define: { 'process.env.NODE_ENV': '"production"' },
  plugins: [
    {
      name: 'bench-workers',
      setup(build) {
        build.onLoad({ filter: /WorkerSum\.tsx$/ }, async ({ path }) => ({
          contents: (await readFile(path, 'utf8')).replace(
            /new URL\([^)]*\)/,
            "new URL('./src/sum.worker.js', import.meta.url)",
          ),
          loader: 'tsx',
        }));
      },
    },
  ],
});
if (!result.success) {
  console.error(result.logs);
  process.exit(1);
}
