import { withDevApp } from '../dev-hmr/dev-app';
import { describe, expect, test } from '../helpers';
import { buildWorkspace } from '../workspace';

// A styled app is bundled from a private copy. Anything that names a file of the
// app by its original path has to end up at the same copy, or it exists twice.
const PAGE = '<!doctype html><head></head><script type="module" src="/src/main.js"></script>';
const SRC = `import { fileURLToPath } from 'node:url';
const src = fileURLToPath(new URL('./src', import.meta.url));`;
const KINDS: Record<string, Record<string, string>> = {
  PostCSS: { 'postcss.config.mjs': 'export default { plugins: [{ postcssPlugin: "none" }] };' },
  Sass: { 'src/x.scss': '$c: red; .x { color: $c }' },
  'CSS Modules': { 'src/x.module.css': '.x { color: red }' },
};
const FILES = {
  'index.html': PAGE,
  'zntc.config.mjs': `${SRC}\nexport default { alias: { '@': src } };`,
  'src/a.js': 'export const a = "MARK_A";',
  'src/b.css': '.once { color: blue }',
  'src/c.css': '@import "@/b.css"; .c { color: red }',
  'src/main.js': `import { a } from "@/a"; import { a as same } from "./a";
import { a as back } from "../../../shared/back.js"; import "@/c.css"; import "./b.css";
console.log(a, same, back);`,
};
const BACK = 'export { a } from "../apps/web/src/a.js";';
const count = (text: string, mark: string) => text.split(mark).length - 1;

describe('CLI: Vite-style app builder > sources of a styled app', () => {
  for (const [kind, extra] of Object.entries(KINDS)) {
    test(`${kind}: an absolute alias and a file outside name the same modules`, () => {
      const files: Record<string, string> = { 'shared/back.js': BACK };
      for (const [path, source] of Object.entries({ ...FILES, ...extra })) {
        files[`apps/web/${path}`] = source;
      }
      const output = buildWorkspace(files);
      expect(count(output, 'MARK_A')).toBe(1);
      expect(count(output, '.once')).toBe(1);
    });
  }

  test('an alias reaches CSS Modules and Sass', () => {
    const output = buildWorkspace({
      'apps/web/index.html': PAGE,
      'apps/web/zntc.config.mjs': FILES['zntc.config.mjs'],
      'apps/web/src/card.module.css': '.card { color: red }',
      'apps/web/src/look.scss': '$c: red; .look { color: $c }',
      'apps/web/src/main.js':
        'import styles from "@/card.module.css"; import "@/look.scss"; console.log(styles.card);',
    });
    expect(output).toMatch(/\.card_card__[\w-]+/);
    expect(output).toMatch(/\.look\s*\{\s*color: red/);
  });

  test('dev: aliases and plugins that return originals keep one copy, which is updated', async () => {
    const config = `${SRC}
export default {
  alias: { '@': src },
  plugins: [{
    name: 'names-the-original',
    setup(build) { build.onResolve({ filter: /^my-a$/ }, () => ({ path: src + '/a.js' })); },
  }],
};`;
    await withDevApp(
      {
        ...FILES,
        ...KINDS['PostCSS'],
        'zntc.config.mjs': config,
        'src/main.js': `import { a } from "@/a"; import { a as same } from "./a";
import { a as resolved } from "my-a"; console.log(a, same, resolved);`,
      },
      async (app) => {
        expect(count(await app.waitFor('/bundle.js', 'MARK_A'), 'MARK_A')).toBe(1);
        await app.edit((n) => app.put('src/a.js', `export const a = "NEXT_A${n}";`), 'update');
        const bundle = await app.waitFor('/bundle.js', 'NEXT_A');
        expect(count(bundle, 'NEXT_A')).toBe(1);
        expect(bundle).not.toContain('MARK_A');
      },
    );
  }, 20000);
});
