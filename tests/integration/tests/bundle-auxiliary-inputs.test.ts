import { afterEach, describe, expect, test } from 'bun:test';
import {
  existsSync,
  readFileSync,
  readdirSync,
  symlinkSync,
  linkSync,
  writeFileSync,
} from 'node:fs';
import { createServer } from 'node:net';
import { join } from 'node:path';
import { createFixture, runNode, runZntcInDir, ZNTC_BIN } from './helpers';

describe('bundle inputs outside the parent module registry', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  afterEach(async () => fixture?.cleanup());

  const refresh = 'node_modules/react-refresh/cjs/react-refresh-runtime.development.js';

  for (const entry of ['entry.js', 'nested/entry.js']) {
    test(`auxiliary input protection covers Refresh aliases and fallback from ${entry}`, async () => {
      const runtime = 'exports.tag = "RUNTIME_SOURCE";';
      fixture = await createFixture({ [entry]: 'console.log("APP_SOURCE");', [refresh]: runtime });
      const { dir } = fixture;
      const args = ['--bundle', '--jobs=1', '--dev', '--platform=browser', entry, '-o'];
      const run = (path: string) => runZntcInDir(dir, [...args, path]);
      const safe = await run('out.js');
      expect(safe.exitCode, safe.stderr).toBe(0);
      expect(readFileSync(join(dir, 'out.js'), 'utf8')).toContain('RUNTIME_SOURCE');
      symlinkSync(refresh, join(dir, 'link.js'));
      linkSync(join(dir, refresh), join(dir, 'hard.js'));
      for (const dest of [refresh, 'link.js', 'hard.js']) {
        const result = await run(dest);
        expect(result.exitCode, dest).not.toBe(0);
        expect(result.stderr).toContain('would overwrite input file');
        expect(readFileSync(join(dir, refresh), 'utf8')).toBe(runtime);
      }
      const allowed = await runZntcInDir(dir, [...args, refresh, '--allow-overwrite']);
      expect(allowed.exitCode, allowed.stderr).toBe(0);
      expect(readFileSync(join(dir, refresh), 'utf8')).toContain('APP_SOURCE');
    });
  }

  for (const worker of [false, true]) {
    test(`auxiliary input protection covers a rejected main candidate and manifest (worker=${worker})`, async () => {
      const code = 'import { value } from "probe";console.log(value);';
      const main = 'node_modules/probe/main.cjs';
      const pkg = 'node_modules/probe/package.json';
      const inputs = {
        [pkg]: '{"main":"./main.cjs","module":"./esm.js"}',
        [main]: 'module.exports={value:4};',
      };
      fixture = await createFixture({
        'entry.js': worker ? 'new Worker(new URL("./worker.js", import.meta.url));' : code,
        'worker.js': code,
        'node_modules/probe/esm.js': 'export const value="ESM_SOURCE";',
        ...inputs,
      });
      for (const [file, data] of Object.entries(inputs)) {
        const result = await runZntcInDir(fixture.dir, [
          '--bundle',
          'entry.js',
          '--platform=browser',
          '-o',
          file,
        ]);
        expect(result.exitCode, file).not.toBe(0);
        expect(result.stderr).toContain('would overwrite input file');
        expect(readFileSync(join(fixture.dir, file), 'utf8')).toBe(data);
        expect(readdirSync(join(fixture.dir, 'node_modules/probe')).length).toBe(3);
      }
    });
  }

  test('auxiliary input protection includes malformed nearest package metadata', async () => {
    fixture = await createFixture({ 'entry.js': 'console.log("ok");', 'package.json': '{bad' });
    const result = await runZntcInDir(fixture.dir, ['--bundle', 'entry.js', '-o', 'package.json']);
    expect(result.exitCode).not.toBe(0);
    expect(result.stderr).toContain('would overwrite input file');
    expect(readFileSync(join(fixture.dir, 'package.json'), 'utf8')).toBe('{bad');
  });

  for (const mode of ['--splitting', '--preserve-modules']) {
    for (const format of ['esm', 'cjs']) {
      test(`${mode} ${format} runs the polyfill before static dependencies, once`, async () => {
        fixture = await createFixture({
          'entry.js': 'import "./dep.js"; console.log("entry", globalThis.count);',
          'dep.js': 'console.log("dep", globalThis.count);',
          'poly.js': 'globalThis.count = (globalThis.count || 0) + 1;',
          'package.json': JSON.stringify({ type: format === 'esm' ? 'module' : 'commonjs' }),
        });
        const { dir } = fixture;
        const result = await runZntcInDir(dir, [
          '--bundle',
          'entry.js',
          mode,
          '--outdir',
          'dist',
          '--format=' + format,
          '--polyfill=' + join(dir, 'poly.js'),
        ]);
        expect(result.exitCode, result.stderr).toBe(0);
        expect((await runNode(join(dir, 'dist', 'entry.js'))).stdout).toBe('dep 1\nentry 1');
      });
    }
    test(`${mode} validates the MF manifest and rewrites a dynamic remote before publication`, async () => {
      fixture = await createFixture({
        'host.js': 'import("app/Widget").then(m => console.log(m.answer));',
        'run.mjs': `globalThis.__mf_runtime = {
          init(o) { if (o.name !== "host") throw Error("wrong host"); },
          loadRemote: async spec => ({answer: spec})
        }; await import("./dist/host.js");`,
        'package.json': '{"type":"module"}',
      });
      const { dir } = fixture;
      const manifest = join(dir, 'mf-manifest.json');
      writeFileSync(
        join(dir, 'zntc.config.json'),
        JSON.stringify({
          mf: { name: 'host', remotes: { app: 'app@' + manifest } },
        }),
      );
      const args = ['--bundle', 'host.js', '--format=esm', mode, '--outdir', 'dist'];
      writeFileSync(manifest, '{"name":"app","exposes":[],"shared":[]}');
      const invalid = await runZntcInDir(dir, args);
      expect(invalid.exitCode).not.toBe(0);
      expect(invalid.stderr).toContain('MfHostExposeMissing');
      expect(existsSync(join(dir, 'dist', 'host.js'))).toBe(false);
      const good = '{"name":"app","exposes":[{"name":"./Widget"}],"shared":[]}';
      writeFileSync(manifest, good);
      const valid = await runZntcInDir(dir, args);
      expect(valid.exitCode, valid.stderr).toBe(0);
      expect((await runNode(join(dir, 'run.mjs'))).stdout).toBe('app/Widget');
      const overwrite = await runZntcInDir(dir, [...args, '--mangle-report=' + manifest]);
      expect(overwrite.exitCode).toBe(0);
      expect(overwrite.stderr).toContain('OutputPathCollision');
      expect(readFileSync(manifest, 'utf8')).toBe(good);
    });
  }

  test('split IIFE preloads a static remote after collecting its actual bindings', async () => {
    fixture = await createFixture({
      'entry.ts': 'import Widget from "app/Widget"; console.log(Widget);',
      'run.mjs': `globalThis.__mf_runtime = { init() {}, loadRemote: async spec => ({ default: spec }) };
        await import("./dist/entry.js");`,
      'mf-manifest.json': '{"name":"app","exposes":[{"name":"./Widget"}],"shared":[]}',
      'zntc.config.json': '{"mf":{"name":"host","remotes":{"app":"app@./mf-manifest.json"}}}',
    });
    const { dir } = fixture;
    const args = ['--bundle', 'entry.ts', '--format=iife', '--splitting', '--outdir', 'dist'];
    const result = await runZntcInDir(dir, args);
    expect(result.exitCode, result.stderr).toBe(0);
    expect((await runNode(join(dir, 'run.mjs'))).stdout).toBe('app/Widget');
    writeFileSync(join(dir, 'mf-manifest.json'), '{"name":"app","exposes":[],"shared":[]}');
    const invalid = await runZntcInDir(dir, args);
    expect(invalid.exitCode).not.toBe(0);
    expect(invalid.stderr).toContain('MfHostExposeMissing');
  });

  test('a static remote referenced solely in a lazy IIFE chunk is validated before startup', async () => {
    fixture = await createFixture({
      'entry.ts': 'import("./lazy.ts").then(m => m.run());',
      'lazy.ts': 'import Widget from "app/Widget"; export function run(){console.log(Widget)}',
      'run.mjs': `import vm from 'node:vm';
        import fs from 'node:fs';
        globalThis.__mf_runtime = { init() {}, loadRemote: async spec => ({ default: spec }) };
        globalThis.importScripts = url => vm.runInThisContext(fs.readFileSync(new URL("./dist/" + url, import.meta.url), "utf8"));
        await import("./dist/entry.js");`,
      'mf-manifest.json': '{"name":"app","exposes":[],"shared":[]}',
      'zntc.config.json': '{"mf":{"name":"host","remotes":{"app":"app@./mf-manifest.json"}}}',
    });
    const { dir } = fixture;
    const args = ['--bundle', 'entry.ts', '--format=iife', '--splitting', '--outdir', 'dist'];
    const invalid = await runZntcInDir(dir, args);
    expect(invalid.exitCode).not.toBe(0);
    expect(invalid.stderr).toContain('MfHostExposeMissing');
    writeFileSync(
      join(dir, 'mf-manifest.json'),
      '{"name":"app","exposes":[{"name":"./Widget"}],"shared":[]}',
    );
    const valid = await runZntcInDir(dir, args);
    expect(valid.exitCode, valid.stderr).toBe(0);
    expect((await runNode(join(dir, 'run.mjs'))).stdout).toBe('app/Widget');
  });

  test('split workers resolve from the final entry directory', async () => {
    fixture = await createFixture({
      'entry.js': 'new Worker(new URL("./worker.js", import.meta.url), {type:"module"});',
      'worker.js': 'console.log("WORKER_EXECUTED");',
      'package.json': '{"type":"module"}',
      'run.mjs': `globalThis.Worker = function (url) { return import(url); };
        await import("./dist/js/entry.js");`,
    });
    const { dir } = fixture;
    const result = await runZntcInDir(dir, [
      '--bundle',
      'entry.js',
      '--format=esm',
      '--splitting',
      '--entry-names=js/[name]',
      '--outdir',
      'dist',
    ]);
    expect(result.exitCode, result.stderr).toBe(0);
    expect((await runNode(join(dir, 'run.mjs'))).stdout).toBe('WORKER_EXECUTED');
  });

  test('nested browser workers resolve against their actual script URL', async () => {
    fixture = await createFixture({
      'entry.js':
        'function launch(document, globalThis, __zntcWorkerBase) { new Worker(new URL("./parent.js", import.meta.url)); } queueMicrotask(() => launch(42, null, "https://wrong.test/"));',
      'parent.js': 'new Worker(new URL("./child.js", import.meta.url));',
      'child.js': 'self.postMessage("CHILD");',
      'check.mjs': `
        import fs from 'node:fs';
        import vm from 'node:vm';
        const run = (url, env) => vm.runInNewContext(
          fs.readFileSync(new URL('./dist/' + url.pathname.split('/').pop(), import.meta.url), 'utf8'),
          { URL, Worker, queueMicrotask, self: {postMessage: console.log}, ...env }
        );
        function Worker(url) {
          if (!url.href.startsWith('https://cdn.test/js/')) throw Error(url.href);
          run(url, { location: url });
        }
        const src = 'https://cdn.test/js/entry.js';
        const document = { currentScript: { src }, baseURI: 'https://site.test/' };
        run(new URL(src), { document, location: { href: 'https://site.test/page/' } });
        document.currentScript = null;
      `,
    });
    const { dir } = fixture;
    const result = await runZntcInDir(dir, [
      '--bundle',
      'entry.js',
      '--format=iife',
      '--platform=browser',
      '-o',
      join(fixture.dir, 'dist', 'entry.js'),
    ]);
    expect(result.exitCode, result.stderr).toBe(0);
    const files = readdirSync(join(dir, 'dist'));
    expect(files.some((p) => /^child-.*\.js$/.test(p))).toBe(true);
    expect((await runNode(join(dir, 'check.mjs'))).stdout).toBe('CHILD');
  });

  test('a cycle in the worker graph is a diagnostic and publishes no output', async () => {
    fixture = await createFixture({
      'entry.js': 'new Worker(new URL("./a.js", import.meta.url));',
      'a.js': 'new Worker(new URL("./b.js", import.meta.url));',
      'b.js': 'new Worker(new URL("./a.js", import.meta.url));',
    });
    const result = await runZntcInDir(fixture.dir, [
      '--bundle',
      'entry.js',
      '--format=esm',
      '-o',
      join(fixture.dir, 'dist', 'entry.js'),
    ]);
    expect(result.exitCode).not.toBe(0);
    expect(result.stderr).toContain('Cyclic worker dependency');
    expect(existsSync(join(fixture.dir, 'dist', 'entry.js'))).toBe(false);
  });

  async function freePort() {
    const listener = createServer();
    await new Promise<void>((resolve) => listener.listen(0, '127.0.0.1', resolve));
    const address = listener.address();
    if (!address || typeof address === 'string') throw new Error('Missing ephemeral port');
    await new Promise<void>((resolve) => listener.close(() => resolve()));
    return address.port;
  }

  test('auxiliary input triggers a live server reload with updated Refresh bytes', async () => {
    fixture = await createFixture({
      'entry.js': 'import "alias"; console.log("ENTRY_UNCHANGED");',
      'tsconfig.json': '{"compilerOptions":{"paths":{"alias":["./a.js"]}}}',
      'a.js': 'console.log("SERVER_A");',
      'b.js': 'console.log("SERVER_B");',
      [refresh]: 'exports.tag = "FIRST_RUNTIME";',
    });
    const { dir } = fixture;
    const port = await freePort();
    const proc = Bun.spawn({
      cmd: [ZNTC_BIN, '--serve', '--bundle', join(dir, 'entry.js'), '--port', String(port)],
      cwd: dir,
      stdout: 'ignore',
      stderr: 'pipe',
    });
    let socket: WebSocket | undefined;
    let log = '';
    const logs = (async () => {
      for await (const data of proc.stderr) log += new TextDecoder().decode(data);
    })();
    try {
      for (let i = 0; i < 200 && !log.includes('[watch] watching'); i++) await Bun.sleep(25);
      expect(log).toContain('[watch] watching');
      const url = `http://127.0.0.1:${port}/bundle.js`;
      expect(await (await fetch(url)).text()).toContain('FIRST_RUNTIME');
      const messages: string[] = [];
      socket = new WebSocket(`ws://127.0.0.1:${port}/__hmr`);
      socket.onmessage = (event) => messages.push(JSON.parse(String(event.data)).type);
      async function waitFor(type: string) {
        for (let i = 0; i < 200 && !messages.includes(type); i++) await Bun.sleep(25);
        expect(messages, log).toContain(type);
      }
      await waitFor('connected');
      writeFileSync(join(dir, refresh), 'exports.tag = "SECOND_RUNTIME";');
      await waitFor('full-reload');
      expect(messages).not.toContain('update-start');
      const rebuilt = await fetch(url);
      expect(rebuilt.status).toBe(200);
      const code = await rebuilt.text();
      expect(code).toContain('SERVER_A');
      expect(code).toContain('SECOND_RUNTIME');
      expect(code).not.toContain('FIRST_RUNTIME');
      // A full reload re-registers the graph. The root directory must still
      // report a stylesheet that didn't exist during either compilation.
      for (let i = 0; i < 200 && log.split('[watch] watching').length < 3; i++) await Bun.sleep(25);
      expect(log.split('[watch] watching').length).toBeGreaterThanOrEqual(3);
      messages.length = 0;
      writeFileSync(
        join(dir, 'tsconfig.json'),
        '{"compilerOptions":{"paths":{"alias":["./b.js"]}}}',
      );
      await waitFor('full-reload');
      const updated = await (await fetch(url)).text();
      expect(updated).toContain('SERVER_B');
      expect(updated).not.toContain('SERVER_A');
      for (let i = 0; i < 200 && log.split('[watch] watching').length < 4; i++) await Bun.sleep(25);
      writeFileSync(join(dir, 'late.css'), 'body { color: blue; }');
      await waitFor('css-update');
    } finally {
      socket?.close();
      proc.kill();
      await proc.exited;
      await logs;
    }
  }, 20000);

  test('standalone serve rejects a missing prelude and serves its repaired contents', async () => {
    fixture = await createFixture({ 'entry.js': 'console.log(globalThis.MARKER);' });
    const { dir } = fixture;
    const poly = join(dir, 'prelude.js');
    const port = await freePort();
    const proc = Bun.spawn({
      cmd: [
        ZNTC_BIN,
        '--serve',
        '--bundle',
        join(dir, 'entry.js'),
        '--port',
        String(port),
        '--polyfill=' + poly,
      ],
      cwd: dir,
      stdout: 'ignore',
      stderr: 'pipe',
    });
    const url = 'http://127.0.0.1:' + port + '/bundle.js';
    try {
      let first: Response | undefined;
      for (let i = 0; i < 60 && !first; i++) {
        await Bun.sleep(50);
        first = await fetch(url).catch(() => undefined);
      }
      expect(first?.status).toBe(500);
      expect(await first!.text()).toContain('prelude.js');
      writeFileSync(poly, 'globalThis.MARKER = "SERVED_PRELUDE";');
      const repaired = await fetch(url);
      expect(repaired.status).toBe(200);
      expect(await repaired.text()).toContain('SERVED_PRELUDE');
    } finally {
      proc.kill();
      await proc.exited;
    }
  }, 10000);
});
