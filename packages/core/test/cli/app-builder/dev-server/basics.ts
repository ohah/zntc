import {
  CLI,
  RUNTIME,
  describe,
  expect,
  findFreePort,
  join,
  mkdirSync,
  mkdtempSync,
  rmSync,
  spawn,
  test,
  tmpdir,
  waitForServer,
  writeFileSync,
} from '../helpers';

describe('CLI: Vite-style app builder > dev server', () => {
  test('dev [root] serves prepared app HTML and development env', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-app-dev-'));
    mkdirSync(join(dir, 'src'), { recursive: true });
    mkdirSync(join(dir, 'public'), { recursive: true });
    writeFileSync(
      join(dir, 'index.html'),
      '<title>%VITE_TITLE%</title><script type="module" src="/src/main.ts"></script>',
    );
    writeFileSync(
      join(dir, 'src', 'main.ts'),
      'console.log(import.meta.env.VITE_TITLE, import.meta.env.MODE, process.env.NODE_ENV);',
    );
    writeFileSync(join(dir, '.env.development'), 'VITE_TITLE=Dev App\n');
    writeFileSync(join(dir, 'public', 'favicon.svg'), '<svg></svg>');

    const port = await findFreePort();
    const proc = spawn(RUNTIME, [CLI, 'dev', dir, `--port=${port}`, '--base', '/app/'], {
      cwd: dir,
    });
    await waitForServer(port);

    try {
      const html = await fetch(`http://localhost:${port}/app/`).then((r) => r.text());
      expect(html).toContain('<title>Dev App</title>');
      expect(html).toContain('src="/app/bundle.js"');

      const js = await fetch(`http://localhost:${port}/app/bundle.js`).then((r) => r.text());
      expect(js).toContain('"Dev App"');
      expect(js).toContain('"development"');
      expect(js).not.toContain('process.env.NODE_ENV');
    } finally {
      proc.kill();
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test('dev [root] runs every module script and inlines imported styles', async () => {
    const parent = mkdtempSync(join(tmpdir(), 'zntc-app-dev-scripts-'));
    const dir = join(parent, 'app');
    mkdirSync(join(dir, 'src'), { recursive: true });
    writeFileSync(
      join(dir, 'index.html'),
      '<link rel="stylesheet" href="./src/main.css"><script type="module" src="./src/one.js"></script>' +
        '<script type="module" src="https://cdn.example/x.js"></script><script type="module" src="./src/two.js"></script>',
    );
    writeFileSync(join(dir, 'src/one.js'), 'console.log("ONE_MARK");');
    writeFileSync(join(dir, 'src/two.js'), 'console.log("TWO_MARK");');
    writeFileSync(join(dir, 'src/main.css'), '@import "../../shared.css" screen;\nbody{color:red}');
    writeFileSync(join(parent, 'shared.css'), '.shared{color:blue}');

    const port = await findFreePort();
    const proc = spawn(RUNTIME, [CLI, 'dev', dir, `--port=${port}`], { cwd: dir });
    await waitForServer(port);
    const get = (path: string) => fetch(`http://localhost:${port}/${path}`).then((r) => r.text());
    try {
      const html = await get('');
      // A browser evaluates one module URL once, so both tags name the bundle.
      expect(html.split('src="/bundle.js"')).toHaveLength(3);
      expect(html).toContain('src="https://cdn.example/x.js"');
      const js = await get('bundle.js');
      expect(js.indexOf('ONE_MARK')).toBeGreaterThan(-1);
      expect(js.indexOf('TWO_MARK')).toBeGreaterThan(js.indexOf('ONE_MARK'));
      const css = await get('src/main.css');
      expect(css).not.toContain('@import');
      expect(css).toContain('@media screen{.shared{color:blue}');

      writeFileSync(join(parent, 'shared.css'), '.shared{color:green}');
      writeFileSync(join(dir, 'src/two.js'), 'console.log("TWO_EDITED");');
      const deadline = Date.now() + 10_000;
      let seen = ['', ''];
      while (Date.now() < deadline) {
        seen = [await get('src/main.css'), await get('bundle.js')];
        if (seen[0].includes('green') && seen[1].includes('TWO_EDITED')) break;
        await Bun.sleep(100);
      }
      expect(seen[0]).toContain('color:green');
      expect(seen[1]).toContain('TWO_EDITED');
    } finally {
      proc.kill();
      rmSync(parent, { recursive: true, force: true });
    }
  }, 30_000);

  test('dev --lazy sends every module script, also with equal file names', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-app-dev-lazy-scripts-'));
    for (const name of ['a', 'b']) {
      mkdirSync(join(dir, name));
      writeFileSync(join(dir, name, 'main.js'), `console.log("FROM_${name}");`);
    }
    writeFileSync(
      join(dir, 'index.html'),
      '<script type="module" src="/a/main.js"></script><script type="module" src="/b/main.js"></script>',
    );
    const port = await findFreePort();
    const proc = spawn(RUNTIME, [CLI, 'dev', dir, '--lazy', `--port=${port}`], { cwd: dir });
    try {
      await waitForServer(port);
      const deadline = Date.now() + 10_000;
      let js = '';
      while (!js.includes('FROM_b') && Date.now() < deadline) {
        js = await fetch(`http://localhost:${port}/bundle.js`).then((r) => r.text());
        await Bun.sleep(50);
      }
      expect(js).toContain('FROM_a');
      expect(js.indexOf('FROM_b')).toBeGreaterThan(js.indexOf('FROM_a'));
    } finally {
      proc.kill();
      rmSync(dir, { recursive: true, force: true });
    }
  }, 30_000);

  test('dev [root] loads root argument config from outside cwd', async () => {
    const parent = mkdtempSync(join(tmpdir(), 'zntc-app-dev-parent-config-'));
    const dir = join(parent, 'app');
    mkdirSync(join(dir, 'src'), { recursive: true });
    writeFileSync(join(dir, 'index.html'), '<script type="module" src="/src/main.ts"></script>');
    writeFileSync(
      join(dir, 'src', 'main.ts'),
      'document.body.textContent = __APP_LABEL__; console.log(__APP_LABEL__);',
    );
    writeFileSync(
      join(dir, 'zntc.config.json'),
      JSON.stringify({ define: { __APP_LABEL__: JSON.stringify('base-config') } }),
    );
    writeFileSync(
      join(dir, 'zntc.config.development.json'),
      JSON.stringify({ define: { __APP_LABEL__: JSON.stringify('root-dev-config') } }),
    );

    const port = await findFreePort();
    const proc = spawn(RUNTIME, [CLI, 'dev', dir, `--port=${port}`], { cwd: parent });
    await waitForServer(port);

    try {
      const js = await fetch(`http://localhost:${port}/bundle.js`).then((r) => r.text());
      expect(js).toContain('"root-dev-config"');
      expect(js).not.toContain('__APP_LABEL__');
    } finally {
      proc.kill();
      rmSync(parent, { recursive: true, force: true });
    }
  });
});
