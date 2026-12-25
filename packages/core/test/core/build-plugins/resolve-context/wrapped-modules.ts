import {
  build,
  describe,
  expect,
  join,
  mkdirSync,
  mkdtempSync,
  rmSync,
  test,
  tmpdir,
  writeFileSync,
} from '../helpers';
import type { ZntcPlugin } from '../helpers';
import { runInNewContext } from 'node:vm';

const plugin: ZntcPlugin = {
  name: 'pages',
  setup(build) {
    build.onResolveContext({ filter: /.*/ }, () => ({ context: ['./a.js', './b.cjs'] }));
  },
};

describe('@zntc/core build + plugins - require.context in a wrapped module', () => {
  test.each(['commonjs', 'module'])('loads the files from a %s entry', async (kind) => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-rc-run-'));
    try {
      const read =
        "log(ctx.keys().join(), ctx('./a.js').default, ctx('./b.cjs').b, late()('./a.js').named)";
      writeFileSync(
        join(dir, 'entry.js'),
        kind === 'module'
          ? `import { ctx, late } from './routes.js'; ${read};`
          : `const { ctx, late } = require('./routes.js'); ${read};`,
      );
      writeFileSync(
        join(dir, 'routes.js'),
        "export const ctx = require.context('./pages', true, /.*/);\nexport function late() { return require.context('./pages', true, /.*/); }",
      );
      mkdirSync(join(dir, 'pages'));
      writeFileSync(join(dir, 'pages/a.js'), "export default 'a'; export const named = 'n';");
      writeFileSync(join(dir, 'pages/b.cjs'), "exports.b = 'b';");

      for (const options of [
        { platform: 'node', format: 'cjs' },
        { platform: 'react-native' },
        { platform: 'react-native', minify: true },
      ] as const) {
        const result = await build({
          entryPoints: [join(dir, 'entry.js')],
          plugins: [plugin],
          write: false,
          ...options,
        });
        const lines: unknown[][] = [];
        runInNewContext(result.outputFiles[0].text, {
          log: (...values: unknown[]) => lines.push(values),
          module: { exports: {} },
        });
        expect(lines).toEqual([['./a.js,./b.cjs', 'a', 'b', 'n']]);
      }
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
