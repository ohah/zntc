import {
  CLI,
  RUNTIME,
  expect,
  existsSync,
  findFreePort,
  join,
  mkdirSync,
  readEvents,
  readFileSync,
  rmSync,
  runCli,
  spawn,
  spawnWatchJson,
  stopSpawnedProcess,
  test,
  unlinkSync,
  waitForEvent,
  waitForServer,
  writeFileSync,
} from '../helpers';
import { scriptPathFromHtml } from '../app-builder/helpers';
import { createWorkspaceFixture } from './config-paths/fixture';

test('workspace functions, mode configs and JS defines share inherited and local env', () => {
  const root = createWorkspaceFixture();
  const app = join(root, 'packages/app');
  try {
    writeFileSync(join(root, '.env.staging'), 'VITE_ROOT=root-only\nVITE_VALUE=root-default');
    writeFileSync(
      join(root, 'zntc.workspace.mjs'),
      `export default ({ command, mode, env }) => {
        if (command !== 'bundle' || mode !== 'staging' || env.VITE_VALUE !== 'root-default')
          throw new Error('wrong workspace environment');
        return ['./packages/*'];
      }`,
    );
    writeFileSync(
      join(root, 'zntc.config.staging.mjs'),
      `export default ({env}) => ({
        define: { ROOT_SEEN: JSON.stringify(env.VITE_VALUE), WINNER: '"root-mode"' },
        publicPath: '/inherited'
      })`,
    );
    writeFileSync(join(app, '.env'), 'VITE_VALUE=app-default\nVITE_SHELL=from-file');
    writeFileSync(join(app, '.env.staging.local'), 'VITE_VALUE=app-mode\nVITE_CUSTOM=local');
    writeFileSync(
      join(app, 'zntc.config.staging.mjs'),
      `export default ({env}) => ({
        banner: '/*' + [env.VITE_ROOT, env.VITE_VALUE, env.VITE_SHELL].join(':') + '*/',
        define: { WINNER: '"app-mode-config"', 'import.meta.env.VITE_CUSTOM': '"from-config"' }
      })`,
    );
    writeFileSync(join(root, 'packages/lib/zntc.config.staging.mjs'), 'throw Error("unselected")');
    writeFileSync(
      join(app, 'entry.ts'),
      `console.log(ROOT_SEEN, WINNER, import.meta.env.MODE, import.meta.env.BASE_URL,
        import.meta.env.VITE_ROOT, import.meta.env.VITE_VALUE, import.meta.env.VITE_CUSTOM,
        import.meta.env.VITE_SHELL, process.env.NODE_ENV);`,
    );
    const args = ['--bundle', '--mode=staging', '--workspace=my-app'];
    const options = { cwd: root, env: { ...process.env, VITE_SHELL: 'from-shell' } };
    const output = () => readFileSync(join(app, 'dist/bundle.js'), 'utf8');
    expect(runCli(args, options).exitCode).toBe(0);
    const result = output();
    for (const value of [
      '/*root-only:app-mode:from-shell*/',
      '"root-default"',
      '"app-mode-config"',
      '"staging"',
      '"/inherited/"',
      '"root-only"',
      '"app-mode"',
      '"from-config"',
      '"from-shell"',
      '"production"',
    ])
      expect(result).toContain(value);
    expect(result).not.toContain('from-file');
    expect(
      runCli([...args, '--define:import.meta.env.VITE_CUSTOM="from-cli"'], options).exitCode,
    ).toBe(0);
    expect(output()).toContain('"from-cli"');
    expect(output()).not.toContain('"from-config"');
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('workspace env-dir replaces both default directories and respects custom prefixes', () => {
  const root = createWorkspaceFixture();
  const app = join(root, 'packages/app');
  try {
    writeFileSync(join(root, '.env'), 'CUSTOM_ROOT=not-root');
    writeFileSync(join(app, '.env'), 'CUSTOM_APP=not-app');
    writeFileSync(
      join(root, 'shared/.env.production'),
      'CUSTOM_OK=from-shared\nVITE_HIDDEN=private-value',
    );
    writeFileSync(
      join(root, 'zntc.config.mjs'),
      `export default ({env}) => ({banner: '/*root:' + env.CUSTOM_OK + '*/'})`,
    );
    writeFileSync(
      join(app, 'zntc.config.production.mjs'),
      `export default ({env}) => ({footer: '/*app:' + env.CUSTOM_OK + '*/'})`,
    );
    writeFileSync(join(app, 'entry.ts'), 'console.log(import.meta.env);');
    const build = (...args: string[]) =>
      runCli(
        [
          '--bundle',
          '--workspace=my-app',
          '--env-dir=../shared',
          '--env-prefix=CUSTOM_',
          '--workspace-config=../zntc.workspace.json',
          ...args,
        ],
        { cwd: join(root, 'packages') },
      );
    expect(build().exitCode).toBe(0);
    const result = readFileSync(join(app, 'dist/bundle.js'), 'utf8');
    expect(result).toContain('/*root:from-shared*/');
    expect(result).toContain('/*app:from-shared*/');
    expect(result).toContain('CUSTOM_OK');
    for (const excluded of ['not-root', 'not-app', 'private-value'])
      expect(result).not.toContain(excluded);
    const shared = join(root, 'shared');
    const blocked = build('--outdir', shared, '--clean');
    expect(blocked.exitCode).not.toBe(0);
    expect(blocked.stderr).toContain('--clean would remove input files');
    expect(readFileSync(join(shared, '.env.production'), 'utf8')).toContain(
      'CUSTOM_OK=from-shared',
    );
    expect(readFileSync(join(shared, 'x.ts'), 'utf8')).toContain('shared');
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('a root target and inline entries run each root config function once', () => {
  const root = createWorkspaceFixture();
  try {
    writeFileSync(join(root, '.env'), 'VITE_ROOT=from-root');
    writeFileSync(join(root, 'zntc.workspace.json'), '[".", {"name":"inline", "outdir":"other"}]');
    for (const file of ['zntc.config.mjs', 'zntc.config.production.mjs']) {
      writeFileSync(
        join(root, file),
        `let calls = 0;
         export default ({env}) => {
           if (++calls !== 1 || env.VITE_ROOT !== 'from-root') throw Error('duplicate or missing env');
           return { entryPoints: ['./shared/x.ts'], outdir: 'dist' };
         };`,
      );
    }
    writeFileSync(join(root, 'shared/x.ts'), 'console.log(import.meta.env.VITE_ROOT)');
    expect(runCli(['--bundle'], { cwd: root }).exitCode).toBe(0);
    for (const output of ['dist', 'other']) {
      expect(readFileSync(join(root, output, 'bundle.js'), 'utf8')).toContain('"from-root"');
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('workspace app build and dev share JS and %KEY% values and separate file-only HTML tokens', async () => {
  const root = createWorkspaceFixture();
  const app = join(root, 'packages/app');
  const options = {
    cwd: root,
    env: { ...process.env, CUSTOM_SHELL: 'from-shell', ZNTC_TITLE: 'not-html' },
  };
  const args = ['--workspace=my-app', '--env-prefix=CUSTOM_'];
  try {
    writeFileSync(join(root, '.env'), 'CUSTOM_ROOT=parent\nZNTC_TITLE=from-file');
    // The page names the entries, not the config.
    writeFileSync(join(app, 'zntc.config.json'), JSON.stringify({ outdir: './dist' }));
    writeFileSync(join(app, '.env'), 'CUSTOM_SHELL=local\nZNTC_SUB=app-html');
    writeFileSync(join(app, '.env.production'), 'CUSTOM_MODE=built');
    writeFileSync(join(app, '.env.development'), 'CUSTOM_MODE=served');
    writeFileSync(
      join(app, 'index.html'),
      '<title>%CUSTOM_ROOT%:%CUSTOM_SHELL%:%CUSTOM_MODE%:<%= ZNTC_TITLE %>:<%= ZNTC_SUB %></title><script type="module" src="/entry.ts"></script>',
    );
    writeFileSync(
      join(app, 'entry.ts'),
      'console.log(import.meta.env.CUSTOM_ROOT, import.meta.env.CUSTOM_SHELL, import.meta.env.CUSTOM_MODE, import.meta.env.ZNTC_TITLE);',
    );
    function check(html: string, js: string, expected: string) {
      expect(html).toContain(
        '<title>parent:from-shell:' + expected + ':from-file:app-html</title>',
      );
      for (const text of ['"parent"', '"from-shell"', JSON.stringify(expected)])
        expect(js).toContain(text);
      expect(js).not.toContain('from-file');
      expect(js).not.toContain('not-html');
    }
    const built = runCli(['build', ...args], options);
    expect(built.exitCode, built.stderr).toBe(0);
    const html = readFileSync(join(app, 'dist/index.html'), 'utf8');
    const script = join(app, 'dist', scriptPathFromHtml(html).slice(1));
    check(html, readFileSync(script, 'utf8'), 'built');
    const port = await findFreePort();
    const proc = spawn(
      RUNTIME,
      [CLI, 'dev', ...args, '--outdir', 'dev-dist', '--strict-port', '--port=' + port],
      {
        ...options,
        detached: process.platform !== 'win32',
        stdio: ['ignore', 'ignore', 'pipe'],
      },
    );
    let stderr = '';
    proc.stderr?.on('data', (chunk) => {
      stderr += chunk;
    });
    try {
      await waitForServer(port).catch((err) => {
        throw new Error(String(err) + '\n' + stderr);
      });
      const url = 'http://localhost:' + port;
      const page = await fetch(url).then((response) => response.text());
      const js = await fetch(url + '/bundle.js').then((response) => response.text());
      check(page, js, 'served');
    } finally {
      await stopSpawnedProcess(proc);
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}, 20000);

test('RN workspace bundles inherit CLI env without replacing RN development flags', () => {
  const root = createWorkspaceFixture();
  const app = join(root, 'packages/app');
  try {
    writeFileSync(join(root, '.env'), 'VITE_ROOT=from-rn-root');
    writeFileSync(join(app, '.env'), 'VITE_APP=from-rn-app');
    writeFileSync(
      join(app, 'entry.ts'),
      'console.log(import.meta.env.VITE_ROOT, import.meta.env.VITE_APP, process.env.NODE_ENV, __DEV__);',
    );
    const result = runCli(
      [
        '--bundle',
        '--platform=react-native',
        '--rn-project-root=' + app,
        '--dev',
        '--workspace=my-app',
        '--outfile',
        'rn.js',
      ],
      { cwd: root },
    );
    expect(result.exitCode, result.stderr).toBe(0);
    const bundle = readFileSync(join(app, 'rn.js'), 'utf8');
    expect(bundle).toContain('from-rn-root');
    expect(bundle).toContain('from-rn-app');
    expect(bundle).toContain('"development"');
    expect(bundle).toContain('__DEV__=true');
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('fan-out protects root and selected package env and mode files before publishing', () => {
  const root = createWorkspaceFixture();
  try {
    const app = join(root, 'packages/app');
    const lib = join(root, 'packages/lib');
    const inputs = [
      join(root, '.env'),
      join(app, '.env.production.local'),
      join(lib, '.env.local'),
      join(root, 'zntc.config.production.json'),
      join(app, 'zntc.config.production.json'),
    ];
    for (const path of inputs) {
      const content = path.endsWith('.json') ? '{"banner":"/*mode*/"}' : 'VITE_INPUT=preserved';
      writeFileSync(path, content);
      writeFileSync(
        join(app, 'zntc.config.json'),
        JSON.stringify({ entryPoints: ['./entry.ts'], outfile: path }),
      );
      const { exitCode, stderr } = runCli(['--bundle'], { cwd: root });
      expect(exitCode).not.toBe(0);
      expect(stderr).toContain('overwrite input');
      expect(readFileSync(path, 'utf8')).toBe(content);
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}, 20000);

test('workspace watch follows only active root and package env and mode inputs, without cleaning again', async () => {
  const root = createWorkspaceFixture();
  const app = join(root, 'packages/app');
  const lib = join(root, 'packages/lib');
  const log = join(root, 'events');
  const errors = join(root, 'errors');
  const modeConfig = join(app, 'zntc.config.development.json');
  const env = join(app, '.env.development.local');
  const output = () => readFileSync(join(app, 'dist/bundle.js'), 'utf8');
  writeFileSync(join(root, '.env'), 'VITE_WATCH=root-1');
  writeFileSync(
    join(app, 'entry.ts'),
    'console.log(import.meta.env.VITE_WATCH, process.env.NODE_ENV)',
  );
  mkdirSync(join(app, 'dist'));
  const keep = join(app, 'dist/keep');
  writeFileSync(keep, 'remove-once');
  const proc = spawnWatchJson(['--bundle', '--workspace=my-app', '--clean'], root, log, errors);
  const count = (type: string) => readEvents(log).filter((event) => event.type === type).length;
  const ready = (n: number) =>
    waitForEvent(log, (e) => e.type === 'ready' && count('ready') >= n, 6000, errors);
  try {
    await ready(1);
    expect(output()).toContain('"root-1"');
    expect(output()).toContain('"development"');
    expect(existsSync(keep)).toBe(false);
    writeFileSync(keep, 'preserved');
    writeFileSync(join(lib, '.env'), 'VITE_WATCH=ignored');
    writeFileSync(join(lib, 'zntc.config.development.json'), '{}');
    writeFileSync(join(app, '.env.production'), 'VITE_WATCH=wrong-mode');
    await Bun.sleep(450);
    expect(count('restart')).toBe(0);
    writeFileSync(join(root, '.env'), 'VITE_WATCH=root-2');
    await ready(2);
    expect(output()).toContain('"root-2"');
    writeFileSync(env, 'VITE_WATCH=app-value');
    await ready(3);
    expect(output()).toContain('"app-value"');
    writeFileSync(join(root, 'zntc.config.development.json'), '{"banner":"/*root-mode*/"}');
    await ready(4);
    expect(output()).toContain('/*root-mode*/');
    writeFileSync(modeConfig, '{"banner":"/*app-mode*/"}');
    await ready(5);
    expect(output()).toContain('/*app-mode*/');
    unlinkSync(modeConfig);
    await ready(6);
    expect(output()).toContain('/*root-mode*/');
    unlinkSync(env);
    await ready(7);
    expect(output()).toContain('"root-2"');
    const config = join(app, 'zntc.config.json');
    unlinkSync(config);
    await waitForEvent(log, (e) => e.type === 'rebuild' && e.success === false, 6000, errors);
    expect(output()).toContain('"root-2"');
    writeFileSync(config, '{"entryPoints":["entry.ts"],"outdir":"dist","footer":"/*restored*/"}');
    await ready(8);
    expect(output()).toContain('/*restored*/');
    expect(count('restart')).toBe(8);
    expect(readFileSync(keep, 'utf8')).toBe('preserved');
  } finally {
    await stopSpawnedProcess(proc);
    rmSync(root, { recursive: true, force: true });
  }
}, 35000);
