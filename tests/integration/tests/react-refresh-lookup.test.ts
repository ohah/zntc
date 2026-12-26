import { afterEach, describe, expect, test } from 'bun:test';
import { spawn, type ChildProcess } from 'node:child_process';
import { mkdirSync, readFileSync, symlinkSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { runInNewContext } from 'node:vm';

import { findFreePort, waitForServer } from '@zntc/test-helpers';

import {
  createFixture,
  killAndWait,
  runNode,
  runZntcInDir,
  ZNTC_BIN,
  ZNTC_JS_CLI,
} from './helpers';

// Where package managers put react-refresh, and links from there to where the app finds it.
const layouts: Record<string, { app: string; at: string; links?: Record<string, string> }> = {
  'npm, next to the app': { app: 'app', at: 'app/node_modules' },
  'a workspace with packages at its root': { app: 'apps/web', at: 'node_modules' },
  pnpm: {
    app: 'apps/web',
    at: 'node_modules/.pnpm/react-refresh@0.18.0/node_modules',
    links: {
      'apps/web/node_modules/react-refresh':
        'node_modules/.pnpm/react-refresh@0.18.0/node_modules/react-refresh',
    },
  },
  'bun with isolated packages': {
    app: 'apps/web',
    at: 'node_modules/.bun/react-refresh@0.18.0/node_modules',
    links: {
      'apps/web/node_modules/react-refresh':
        'node_modules/.bun/react-refresh@0.18.0/node_modules/react-refresh',
    },
  },
  'an app that is reached through a link': {
    app: 'elsewhere/web',
    at: 'workspace/node_modules',
    links: { 'elsewhere/web': 'workspace/apps/web' },
  },
};

const packageFiles = (dir: string, tag: string) => ({
  [`${dir}/react-refresh/package.json`]: '{"name":"react-refresh","main":"runtime.js"}',
  [`${dir}/react-refresh/runtime.js`]:
    'module.exports = require("./cjs/react-refresh-runtime.development.js");',
  [`${dir}/react-refresh/cjs/react-refresh-runtime.development.js`]: `exports.tag = ${JSON.stringify(tag)};`,
});

describe('the runtime of React Fast Refresh', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  let server: ChildProcess | undefined;

  afterEach(async () => {
    if (server) await killAndWait(server);
    server = undefined;
    await fixture?.cleanup();
  });

  const install = async (name: string) => {
    const { app, at, links = {} } = layouts[name]!;
    const real = links[app] ?? app;
    fixture = await createFixture({
      [`${real}/index.html`]:
        '<!doctype html><title>x</title><script type="module" src="/src/main.js"></script>',
      [`${real}/src/main.js`]: 'console.log(globalThis.__ReactRefresh?.tag);',
      ...packageFiles(at, 'INSTALLED'),
      'cwd/.keep': '',
    });
    for (const [path, target] of Object.entries(links)) {
      mkdirSync(dirname(join(fixture.dir, path)), { recursive: true });
      symlinkSync(join(fixture.dir, target), join(fixture.dir, path), 'junction');
    }
    return { app: join(fixture.dir, app), cwd: join(fixture.dir, 'cwd') };
  };

  const start = async (command: string, args: string[], cwd: string) => {
    const port = await findFreePort();
    let log = '';
    server = spawn(command, [...args, '--port', String(port)], { cwd });
    server.stdout!.on('data', (chunk) => (log += chunk));
    server.stderr!.on('data', (chunk) => (log += chunk));
    await waitForServer(port);
    return {
      log: () => log,
      get: async (path: string) => (await fetch(`http://localhost:${port}${path}`)).text(),
    };
  };

  const tagSetBy = (script: string) => {
    const page: Record<string, unknown> = { console };
    page.window = page.globalThis = page;
    runInNewContext(script, page);
    return (page.__ReactRefresh as { tag?: string } | undefined)?.tag;
  };

  for (const name of Object.keys(layouts)) {
    test(`is part of the bundle: ${name}`, async () => {
      const { app, cwd } = await install(name);
      const out = join(cwd, 'out.js');
      const args = ['--bundle', '--dev', '--platform=browser', join(app, 'src/main.js'), '-o', out];
      const result = await runZntcInDir(cwd, args);
      expect(result.exitCode, result.stderr).toBe(0);
      expect(result.stderr).not.toContain('react-refresh not found');
      expect((await runNode(out)).stdout).toBe('INSTALLED');
    });

    test(`is served by the development servers: ${name}`, async () => {
      const { app, cwd } = await install(name);
      const dev = await start('node', [ZNTC_JS_CLI, 'dev', app], cwd);
      expect(tagSetBy(await dev.get('/__zntc_react_refresh__'))).toBe('INSTALLED');
      expect((await dev.get('/bundle.js')).includes('INSTALLED')).toBe(true);
      expect(dev.log()).not.toContain('react-refresh not found');
      await killAndWait(server!);

      const native = await start(ZNTC_BIN, ['--serve', '--bundle', join(app, 'src/main.js')], cwd);
      expect(tagSetBy(await native.get('/@react-refresh'))).toBe('INSTALLED');
      expect((await native.get('/bundle.js')).includes('INSTALLED')).toBe(true);
    }, 30000);
  }

  test('comes from the nearest folder', async () => {
    fixture = await createFixture({
      'apps/web/src/main.js': 'console.log(globalThis.__ReactRefresh?.tag);',
      ...packageFiles('node_modules', 'ROOT'),
      ...packageFiles('apps/web/node_modules', 'OWN'),
    });
    const { dir } = fixture;
    const args = [
      '--bundle',
      '--dev',
      '--platform=browser',
      'apps/web/src/main.js',
      '-o',
      'out.js',
    ];
    const result = await runZntcInDir(dir, args);
    expect(result.exitCode, result.stderr).toBe(0);
    expect((await runNode(join(dir, 'out.js'))).stdout).toBe('OWN');
  });

  test('is optional', async () => {
    fixture = await createFixture({ 'src/main.js': 'console.log("ran");' });
    const { dir } = fixture;
    const args = ['--bundle', '--dev', '--platform=browser', 'src/main.js', '-o', 'out.js'];
    const result = await runZntcInDir(dir, args);
    expect(result.exitCode, result.stderr).toBe(0);
    // A program without React does not need it.
    expect(result.stderr).not.toContain('react-refresh');
    expect(readFileSync(join(dir, 'out.js'), 'utf8')).not.toContain('__r.injectIntoGlobalHook');
    expect((await runNode(join(dir, 'out.js'))).stdout).toBe('ran');
  });

  test('is missed when the program uses React', async () => {
    fixture = await createFixture({
      'src/main.js': 'import React from "react"; console.log(React.name);',
      'node_modules/react/package.json': '{ "main": "index.js" }',
      'node_modules/react/index.js': 'exports.name = "ran";',
    });
    const { dir } = fixture;
    const args = ['--bundle', '--dev', '--platform=browser', 'src/main.js', '-o', 'out.js'];
    const result = await runZntcInDir(dir, args);
    expect(result.exitCode, result.stderr).toBe(0);
    expect(result.stderr).toContain('react-refresh not found');
    expect((await runNode(join(dir, 'out.js'))).stdout).toBe('ran');
  });
});
