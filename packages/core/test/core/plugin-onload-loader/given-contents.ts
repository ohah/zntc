import {
  afterAll,
  beforeAll,
  describe,
  test,
  expect,
  build,
  mkdtempSync,
  writeFileSync,
  rmSync,
  join,
  tmpdir,
  runBundleStdout,
  vitePlugin,
  type ZntcPlugin,
} from '../helpers';

describe('@zntc/core plugin onLoad > the contents replace the file', () => {
  let dir: string;
  beforeAll(() => {
    dir = mkdtempSync(join(tmpdir(), 'zntc-given-contents-'));
    writeFileSync(join(dir, 'dep.js'), "console.log('from the file'); export const x = 1;");
    writeFileSync(join(dir, 'dep.json'), '{"from":"file"}');
    writeFileSync(join(dir, 'dep.css'), 'a{color:red}');
    writeFileSync(join(dir, 'dep.txt'), 'from the file');
    writeFileSync(join(dir, 'dep.png'), 'from the file');
    for (const name of ['dep.js', 'dep.json', 'dep.css', 'dep.txt', 'dep.png']) {
      writeFileSync(
        join(dir, `${name}.entry.js`),
        `import * as dep from './${name}'; console.log(JSON.stringify(dep.default ?? Object.keys(dep)));`,
      );
    }
  });
  afterAll(() => rmSync(dir, { recursive: true, force: true }));

  const load = (result: unknown): ZntcPlugin => ({
    name: 'given',
    setup(build) {
      build.onLoad({ filter: /dep\.\w+$/ }, () => result as never);
    },
  });

  async function run(name: string, plugin: ZntcPlugin) {
    const result = await build({
      entryPoints: [join(dir, `${name}.entry.js`)],
      plugins: [plugin],
      outdir: join(dir, 'out'),
      platform: 'node',
      write: false,
    });
    expect(result.errors).toEqual([]);
    const script = result.outputFiles.find((file) => file.path.endsWith('.js'))!;
    const rest = result.outputFiles.filter((file) => file !== script).map((file) => file.text);
    return [await runBundleStdout(script.text), ...rest];
  }

  test.each([
    ['an empty string', load({ contents: '' })],
    ['no bytes', load({ contents: new Uint8Array(0) })],
    ['an empty string with a loader', load({ contents: '', loader: 'ts' })],
    [
      'an empty transform',
      {
        name: 'transform',
        setup(build) {
          build.onTransform({ filter: /dep\.js$/ }, () => ({ code: '' }));
        },
      } satisfies ZntcPlugin,
    ],
    [
      'an empty load of a Vite plugin',
      vitePlugin({ name: 'vite', load: (id) => (id.endsWith('dep.js') ? '' : null) }),
    ],
    [
      'an empty transform of a Vite plugin',
      vitePlugin({
        name: 'vite',
        transform: (_code, id) => (id.endsWith('dep.js') ? { code: '' } : null),
      }),
    ],
  ])('%s is an empty module', async (_name, plugin) => {
    expect(await run('dep.js', plugin)).toEqual(['[]']);
  });

  test('a stylesheet, a text and a data file without a loader are JavaScript', async () => {
    for (const name of ['dep.css', 'dep.txt', 'dep.json'])
      expect(await run(name, load({ contents: '' }))).toEqual(['[]']);
  });

  test("loader='css'", async () => {
    expect(await run('dep.css', load({ contents: 'b{color:blue}', loader: 'css' }))).toEqual([
      '[]',
      'b{color:blue}\n',
    ]);
    const empty = await run('dep.css', load({ contents: '', loader: 'css' }));
    expect(empty.slice(1).join('').trim()).toBe('');
  });

  test("loader='json'", async () => {
    expect(await run('dep.json', load({ contents: '{"from":"plugin"}', loader: 'json' }))).toEqual([
      '{"from":"plugin"}',
    ]);
  });

  test.each(['file', 'copy'])("loader='%s'", async (loader) => {
    for (const contents of ['from the plugin', '']) {
      const [url, asset] = await run('dep.png', load({ contents, loader }));
      expect(url).toMatch(/^"\.\/dep-[0-9a-f]+\.png"$/);
      expect(asset).toBe(contents);
    }
  });
});
