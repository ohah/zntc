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

// A browser may keep a file with a hash in its name for ever. So a name must never stand for two
// different contents, and what did not change should keep its name.
describe('CLI: Vite-style app builder > hashed names', () => {
  const files: Record<string, string> = {
    'index.html':
      '<link rel="preload" as="style" href="/css/linked.css"><link rel="stylesheet" href="/css/linked.css">' +
      '<link rel="stylesheet" href="./css/linked.css?print"><script type="module" src="/main.js"></script>',
    'css/linked.css': "@import './part.css';\n.linked{color:red}",
    'css/part.css': '.part{color:red}',
    'main.js': "import './main.css';\nconsole.log('MAIN', () => import('./page.js'));",
    'main.css': '.main{color:red}',
    'page.js': "import './page.css';\nconsole.log('PAGE');",
    'page.css': '.page{color:red}',
  };
  const create = () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-app-hashed-'));
    mkdirSync(join(dir, 'css'));
    for (const [name, text] of Object.entries(files)) writeFileSync(join(dir, name), text);
    return dir;
  };
  /** Builds, and returns each script and sheet that the page, or what it loads, asks for. */
  const build = (dir: string, flags: string[]) => {
    const outdir = join(dir, 'dist');
    const args = ['build', dir, '--outdir', outdir, '--clean', ...flags];
    const { exitCode, stderr } = runCli(args, { cwd: dir });
    expect(exitCode, stderr).toBe(0);
    const html = readFileSync(join(outdir, 'index.html'), 'utf8');
    const loaded: Record<string, string> = {};
    const add = (text: string) => {
      // Not `"page.js"() {`, the name of a module in a script.
      const names = /["(]\.?\/?((?:css\/)?[\w-]+\.(?:js|css))(?:\?\w+)?["#)](?!\()/g;
      for (const [, name] of text.matchAll(names)) {
        if (loaded[name] !== undefined) continue;
        loaded[name] = readFileSync(join(outdir, name), 'utf8');
        add(loaded[name]);
      }
    };
    add(html);
    return { html, loaded };
  };
  const nameOf = ({ loaded }: ReturnType<typeof build>, text: string) =>
    Object.keys(loaded).find((name) => loaded[name].includes(text))!;

  const all = ['MAIN', 'PAGE', '.linked', '.main', '.page'];
  const cases: [flags: string[], renamed: Record<string, string[]>][] = [
    [
      [],
      {
        // The entry names the sheet of the lazy page, but not its own: the page links that one.
        'main.css': ['.main'],
        'page.css': ['MAIN', '.page'],
        'css/linked.css': ['.linked'],
        'css/part.css': ['.linked'],
        'page.js': ['MAIN', 'PAGE'],
        'main.js': ['MAIN'],
      },
    ],
    [
      // One script, and one sheet for all that it imports.
      ['--no-splitting', '--sourcemap'],
      {
        'main.css': ['.main', '.page'],
        'css/part.css': ['.linked'],
        'page.js': ['MAIN', 'PAGE'],
      },
    ],
  ];
  for (const [flags, renamed] of cases) {
    test('a script or sheet gets a new name with new contents, and only then ' + flags, () => {
      const dir = create();
      try {
        const before = build(dir, flags);
        for (const name of Object.keys(before.loaded))
          expect(name).toMatch(/-[0-9a-f]{8}\.(js|css)$/);
        // The preload link and both links to the same sheet.
        expect(before.html.split(nameOf(before, '.linked'))).toHaveLength(4);
        expect(build(dir, flags)).toEqual(before);
        for (const [file, expected] of Object.entries(renamed)) {
          const changed = file.endsWith('.css')
            ? files[file].replace('red', 'blue')
            : files[file] + "\nconsole.log('changed');";
          writeFileSync(join(dir, file), changed);
          const after = build(dir, flags);
          writeFileSync(join(dir, file), files[file]);
          const different = all.filter((text) => nameOf(before, text) !== nameOf(after, text));
          expect([file, ...different]).toEqual([file, ...expected]);
          for (const [name, text] of Object.entries(after.loaded))
            expect(before.loaded[name] ?? text, name).toBe(text);
        }
      } finally {
        rmSync(dir, { recursive: true, force: true });
      }
    });
  }

  test('one script, without splitting: by option and by config', () => {
    const dir = create();
    try {
      const byOption = build(dir, ['--no-splitting']);
      writeFileSync(join(dir, 'zntc.config.json'), '{"splitting":false}');
      expect(build(dir, [])).toEqual(byOption);
      const names = Object.keys(byOption.loaded).map((name) => name.replace(/-[0-9a-f]{8}/, ''));
      expect(names.sort()).toEqual(['css/linked.css', 'main.css', 'main.js']);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test('the source map has the name of the single script', () => {
    const dir = create();
    try {
      const { loaded } = build(dir, ['--no-splitting', '--sourcemap']);
      const [script] = Object.keys(loaded).filter((name) => name.endsWith('.js'));
      expect(script).toMatch(/^main-/);
      expect(loaded[script]).toContain('//# sourceMappingURL=' + script + '.map');
      const map = readFileSync(join(dir, 'dist', script + '.map'), 'utf8');
      expect(JSON.parse(map).file).toBe(script);
      expect(map + loaded[script]).not.toContain('zntc3f9d61c07be25a48');
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
