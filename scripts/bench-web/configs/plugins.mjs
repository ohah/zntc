// What Rolldown and Rollup need for an application: style sheets, images and workers. The public
// benchmark that some projects come from does the style sheets in the same way.
import { readFile } from 'node:fs/promises';
import { basename, dirname, join } from 'node:path';
import { transform } from 'lightningcss';

export function styles({ minify }) {
  const sheets = new Map();
  return {
    name: 'bench-styles',
    buildStart: () => sheets.clear(),
    async load(id) {
      if (!id.endsWith('.css')) return null;
      const { code, exports } = transform({
        filename: id,
        code: await readFile(id),
        cssModules: id.endsWith('.module.css'),
        minify,
      });
      sheets.set(id, code.toString());
      const names = Object.fromEntries(
        Object.entries(exports ?? {}).map(([name, value]) => [name, value.name]),
      );
      return {
        code: exports ? `export default ${JSON.stringify(names)};` : 'export {};',
        moduleType: 'js',
        moduleSideEffects: !exports,
      };
    },
    generateBundle() {
      if (sheets.size === 0) return;
      const source = [...sheets.keys()].sort().map((id) => sheets.get(id));
      this.emitFile({ type: 'asset', fileName: 'styles.css', source: source.join('\n') });
    },
  };
}

/** Rolldown can do this without a plugin. */
export const images = () => ({
  name: 'bench-images',
  async load(id) {
    if (!/\.(svg|png)$/.test(id)) return null;
    const source = await readFile(id);
    const file = this.emitFile({ type: 'asset', name: basename(id), source });
    return `export default import.meta.ROLLUP_FILE_URL_${file};`;
  },
});

const WORKER = /new URL\((['"])(\.[^'"]+\.worker\.ts)\1, import\.meta\.url\)/;

export const workers = () => ({
  name: 'bench-workers',
  transform(code, id) {
    const found = WORKER.exec(code);
    if (!found) return null;
    const file = this.emitFile({ type: 'chunk', id: join(dirname(id), found[2]) });
    return { code: code.replace(WORKER, `import.meta.ROLLUP_FILE_URL_${file}`), map: null };
  },
});

/** esbuild builds the worker as one more entry, so only its name in the code has to change. */
export const esbuildWorkers = {
  name: 'bench-workers',
  setup(build) {
    build.onLoad({ filter: /WorkerSum\.tsx$/ }, async ({ path }) => {
      const code = await readFile(path, 'utf8');
      const change = (_, quote, file) =>
        `new URL('./${basename(file, '.ts')}.js', import.meta.url)`;
      return { contents: code.replace(WORKER, change), loader: 'tsx' };
    });
  },
};
