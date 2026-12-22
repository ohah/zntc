import { readdirSync, symlinkSync } from 'node:fs';
import { dirname } from 'node:path';

import {
  describe,
  expect,
  join,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  runCli,
  test,
  tmpdir,
  writeFileSync,
} from '../helpers';

const page = (head = '') =>
  `<!doctype html><html><head>${head}</head><body><script type="module" src="/src/main.js"></script></body></html>`;
const plugin = (body: string) =>
  `module.exports = { plugins: [{ postcssPlugin: 'test', Once(root) { ${body} } }] };`;
// Replaces `@inline "./file"` by a rule naming the contents of that file.
const INLINE = plugin(`
  const { readFileSync } = require('node:fs');
  const { dirname, join } = require('node:path');
  root.walkAtRules('inline', (rule) => {
    const file = join(dirname(root.source.input.file), rule.params.slice(1, -1));
    rule.replaceWith('.inlined{content:"' + readFileSync(file, 'utf8') + '"}');
  });`);

/** Build `apps/web` of a workspace made of `files` and return all its output. */
function buildWorkspace(files: Record<string, string>, link?: string): string {
  const workspace = mkdtempSync(join(tmpdir(), 'zntc-app-outside-'));
  try {
    for (const [path, contents] of Object.entries(files)) {
      mkdirSync(dirname(join(workspace, path)), { recursive: true });
      writeFileSync(join(workspace, path), contents);
    }
    let app = join(workspace, 'apps/web');
    if (link) {
      symlinkSync(app, join(workspace, link), 'dir');
      app = join(workspace, link);
    }
    const outdir = join(workspace, 'out');
    const { exitCode, stderr } = runCli(['build', app, '--outdir', outdir], { cwd: workspace });
    expect(stderr).not.toContain('error');
    expect(exitCode).toBe(0);
    // What is outside the app is only read.
    for (const [path, contents] of Object.entries(files)) {
      expect(readFileSync(join(workspace, path), 'utf8')).toBe(contents);
    }
    return readdirSync(outdir, { withFileTypes: true })
      .filter((entry) => entry.isFile())
      .map((entry) => readFileSync(join(outdir, entry.name), 'utf8'))
      .join('\n');
  } finally {
    rmSync(workspace, { recursive: true, force: true });
  }
}

describe('CLI: Vite-style app builder > styled apps that use files outside', () => {
  const STYLED: Record<string, Record<string, string>> = {
    PostCSS: {
      'apps/web/postcss.config.cjs': INLINE,
      'apps/web/src/style.css': '@inline "../../../shared/mark.txt";',
      'apps/web/src/main.js': 'import "./style.css";',
      'shared/mark.txt': 'FROM_STYLE',
    },
    Sass: {
      'apps/web/src/style.scss': '@use "../../../shared/tokens"; .a{content:tokens.$mark}',
      'apps/web/src/main.js': 'import "./style.scss";',
      'shared/_tokens.scss': '@forward "../tokens/mark";',
      'tokens/_mark.scss': '$mark: "FROM_STYLE";',
    },
    'CSS Modules': {
      'apps/web/src/style.module.css': '.a{content:"FROM_STYLE"}',
      'apps/web/src/main.js': 'import styles from "./style.module.css"; console.log(styles);',
    },
  };
  for (const [name, files] of Object.entries(STYLED)) {
    test(`${name}: relative paths and packages installed above the app`, () => {
      const output = buildWorkspace({
        ...files,
        'apps/web/index.html': page('<script src="../../shared/classic.js"></script>'),
        'apps/web/src/main.js': `${files['apps/web/src/main.js']}
import "../../../shared/module.js";
import "../../../shared/plain.css";
import version from "react";
console.log(version);`,
        'shared/classic.js': '"FROM_CLASSIC"',
        'shared/module.js': 'import "dep"; console.log("FROM_MODULE");',
        'shared/plain.css': '.plain{content:"FROM_CSS"}',
        'node_modules/dep/package.json': '{"name":"dep","main":"index.js"}',
        'node_modules/dep/index.js': 'console.log("FROM_DEP");',
        // The CLI has a package of this name too.
        'node_modules/react/package.json': '{"name":"react","main":"index.js"}',
        'node_modules/react/index.js': 'export default "FROM_WORKSPACE";',
      });
      for (const mark of ['STYLE', 'CLASSIC', 'MODULE', 'CSS', 'DEP', 'WORKSPACE']) {
        expect(output).toContain(`FROM_${mark}`);
      }
    });
  }

  test('an app opened through a link', () => {
    const output = buildWorkspace(
      { ...STYLED['PostCSS'], 'apps/web/index.html': page() },
      'link-to-web',
    );
    expect(output).toContain('FROM_STYLE');
  });

  test('a PostCSS config above the app is not applied', () => {
    const output = buildWorkspace({
      ...STYLED['Sass'],
      'apps/web/index.html': page(),
      'postcss.config.cjs': plugin("root.append({ selector: '.from-workspace-config' });"),
    });
    expect(output).toContain('FROM_STYLE');
    expect(output).not.toContain('from-workspace-config');
  });
});
