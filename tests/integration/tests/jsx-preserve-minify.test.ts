import { afterEach, describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { readFile, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

const files = {
  'app.jsx': `import { View } from './view.js';
import * as Lib from './view.js';
const Panel = ({ kids }) => <View>{kids}</View>;
const unused = () => <Panel />;
function App({ Tag, list }) {
  const Local = Tag;
  const Only = Lib.Text;
  return (
    <Panel
      kids={list.map((item) => (
        <Local key={item} {...{ item }}>
          text
        </Local>
      ))}
    >
      <Lib.Text a="b" />
      <>{list.length > 1 ? <Only /> : <b>one</b>}</>
    </Panel>
  );
}
console.log(JSON.stringify(<App Tag={Lib.Item} list={[1, 2]} />));
`,
  'view.js': `export const View = ({ children }) => ['view', children];
export const Text = ({ a }) => ['text', a];
export const Item = ({ item, children }) => ['item', item, children];
`,
};
const expected = JSON.stringify([
  'view',
  [
    [
      ['item', 1, ['text']],
      ['item', 2, ['text']],
    ],
  ],
]);

/** Calls every component, so that a tag with the wrong name shows. */
const factory = `const React = {
  Fragment: ({ children }) => children,
  createElement: (type, props, ...children) =>
    typeof type === 'string' ? [type, children] : type({ ...props, children }),
};
`;

describe('JSX that stays JSX', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  for (const minify of ['', '--minify-syntax', '--minify-identifiers', '--minify']) {
    for (const bundle of [true, false]) {
      test(`${bundle ? 'a bundle' : 'one file'} runs with ${minify || 'no minification'}`, async () => {
        const fx = await createFixture(files);
        cleanup = fx.cleanup;
        const out = join(fx.dir, 'out.jsx');
        const args = ['app.jsx', '--jsx=preserve', '-o', out, ...(minify ? [minify] : [])];
        const result = await runZntcInDir(
          fx.dir,
          bundle ? ['--bundle', '--format=esm', ...args] : args,
        );
        expect(result.stderr).not.toContain('error');
        expect(result.exitCode).toBe(0);
        const code = await readFile(out, 'utf8');
        expect(code).toMatch(/<[A-Z_$][\w$]*[ >/]/);
        const calls = new Bun.Transpiler({
          loader: 'jsx',
          tsconfig: { compilerOptions: { jsx: 'react' } },
        }).transformSync(code);
        await writeFile(join(fx.dir, 'run.mjs'), factory + calls);
        const run = spawnSync('node', [join(fx.dir, 'run.mjs')], { encoding: 'utf8' });
        expect(run.stderr).toBe('');
        expect(run.stdout.trim()).toBe(expected);
      });
    }
  }
});
