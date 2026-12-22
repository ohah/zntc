import { describe, test } from '../helpers';
import { withDevApp } from './dev-app';

const POSTCSS = {
  'postcss.config.mjs': 'export default { plugins: [{ postcssPlugin: "none" }] };',
};

describe('CLI: Vite-style app builder > dev HMR > files created after their import', () => {
  for (const [kind, extra] of Object.entries({ plain: {}, PostCSS: POSTCSS })) {
    for (const path of ['src/late.ts', 'src/new/folder/late.js']) {
      test(`${kind}: ${path} is picked up and then followed`, async () => {
        await withDevApp(
          {
            ...extra,
            'index.html': '<head></head><script type="module" src="/src/main.js"></script>',
            'src/main.js': 'console.log("FIRST");',
          },
          async (app) => {
            await app.waitFor('/bundle.js', 'FIRST');
            const specifier = path.replace('src/', './').replace('.ts', '');
            await app.edit(
              (n) =>
                app.put('src/main.js', `import { v } from "${specifier}"; console.log(v, ${n});`),
              'error',
            );
            // Written once: nothing else may be what makes the server look again.
            app.put(path, 'export const v = "ARRIVED";');
            await app.waitFor('/bundle.js', 'ARRIVED');
            await app.edit((n) => app.put(path, `export const v = "EDITED${n}";`), 'update');
            await app.waitFor('/bundle.js', 'EDITED');
          },
        );
      }, 25000);
    }
  }
});
