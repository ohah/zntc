import { withDevApp } from '../dev-hmr/dev-app';
import { describe, expect, test } from '../helpers';
import { buildWorkspace } from '../workspace';

const PAGE = '<!doctype html><head></head><script type="module" src="/src/main.tsx"></script>';
const LABEL = 'export const label = "FROM_PATHS";';
const MAIN = 'import { label } from "@/label"; console.log(<b>{label}</b>);';
const tsconfig = (compilerOptions: object, base?: string) =>
  JSON.stringify({ extends: base, compilerOptions });

describe('CLI: Vite-style app builder > tsconfig of the app', () => {
  test('build uses its paths and JSX options', () => {
    const output = buildWorkspace({
      'apps/web/index.html': PAGE,
      'apps/web/tsconfig.json': tsconfig({ jsxFactory: 'h', paths: { '@/*': ['./src/*'] } }),
      'apps/web/src/label.ts': LABEL,
      'apps/web/src/main.tsx': MAIN,
    });
    expect(output).toContain('FROM_PATHS');
    expect(output).toContain('h("b"');
  });

  test('build prefers the one closest to the entry', () => {
    const output = buildWorkspace({
      'apps/web/index.html': PAGE,
      'apps/web/tsconfig.json': tsconfig({ paths: { '@/*': ['./wrong/*'] } }),
      'apps/web/src/tsconfig.json': tsconfig({ paths: { '@/*': ['./*'] } }),
      'apps/web/src/label.ts': LABEL,
      'apps/web/src/main.tsx': MAIN,
    });
    expect(output).toContain('FROM_PATHS');
  });

  // Paths are relative to the file that declares them, not to the one extending it.
  const inherited = tsconfig({ paths: { '@/*': ['./apps/web/src/*'] } });
  for (const [kind, extra] of Object.entries({
    plain: {},
    PostCSS: {
      'apps/web/postcss.config.mjs': 'export default { plugins: [{ postcssPlugin: "none" }] };',
    },
  })) {
    test(`build follows paths inherited from above the app (${kind})`, () => {
      const output = buildWorkspace({
        ...extra,
        'tsconfig.base.json': inherited,
        'apps/web/index.html': PAGE,
        'apps/web/tsconfig.json': tsconfig({}, '../../tsconfig.base.json'),
        'apps/web/src/label.ts': LABEL,
        'apps/web/src/main.tsx': `import { label as same } from "./label"; console.log(same);${MAIN}`,
      });
      expect(output.split('FROM_PATHS').length - 1).toBe(1);
    });
  }

  test('dev follows paths inherited from above the app', async () => {
    await withDevApp(
      {
        '../tsconfig.base.json': tsconfig({ paths: { '@/*': ['./app/src/*'] } }),
        'index.html': PAGE,
        'tsconfig.json': tsconfig({}, '../tsconfig.base.json'),
        'src/label.ts': LABEL,
        'src/main.tsx': MAIN,
      },
      async (app) => {
        await app.waitFor('/bundle.js', 'FROM_PATHS');
      },
    );
  });
});
