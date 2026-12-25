import { afterEach, describe, expect, test } from 'bun:test';
import { execFileSync, spawn, type ChildProcess } from 'node:child_process';
import { existsSync, readdirSync, writeFileSync } from 'node:fs';
import { createServer, get } from 'node:http';
import type { AddressInfo } from 'node:net';
import { join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { runInNewContext } from 'node:vm';

import { findFreePort, waitForServer } from '@zntc/test-helpers';

import { createFixture, killAndWait, ZNTC_BIN, ZNTC_JS_CLI } from './helpers';

const clis = [
  ['native', [ZNTC_BIN]],
  ['node', ['node', ZNTC_JS_CLI]],
  ['bun', ['bun', ZNTC_JS_CLI]],
] as const;

/** `#` and `?` start a suffix in an import, so only the page and its stylesheets use those. */
const importable = ['plain', '한글 파일', '100%', 'a%20b', "it's (1)&copy"];
const names = [...importable, 'a#b', 'q?x'];

const encode = (name: string) => encodeURIComponent(name).replaceAll("'", '%27');
/** Longer than what is put into the bundle as a data URL. */
const image = (id: string) =>
  `<svg xmlns="http://www.w3.org/2000/svg">${id}|${' '.repeat(5000)}</svg>`;
const idOf = (svg: string) => /svg">(.*?)\|/.exec(svg)?.[1] ?? svg;

let running: ChildProcess[] = [];
let cleanups: (() => Promise<void>)[] = [];
afterEach(async () => {
  await Promise.all(running.map(killAndWait));
  for (const cleanup of cleanups) await cleanup();
  running = [];
  cleanups = [];
});

async function fixtureOf(files: Record<string, string>): Promise<string> {
  const fixture = await createFixture(files);
  cleanups.push(fixture.cleanup);
  return fixture.dir;
}

async function start([bin, ...first]: readonly string[], args: string[], cwd: string) {
  const port = await findFreePort();
  const proc = spawn(bin!, [...first, ...args, '--port', String(port)], { cwd, stdio: 'ignore' });
  running.push(proc);
  await waitForServer(port);
  return port;
}

/** Unlike fetch(), sends the path as it is. */
function request(port: number, path: string): Promise<{ status: number; body: string }> {
  return new Promise((resolve, reject) => {
    get({ port, host: 'localhost', path }, (response) => {
      let body = '';
      response.setEncoding('utf8').on('data', (chunk) => (body += chunk));
      response.on('end', () => resolve({ status: response.statusCode!, body }));
    }).on('error', reject);
  });
}

function app(): Record<string, string> {
  const files: Record<string, string> = {};
  let head = '';
  let body = '';
  let script = 'const urls = [];\nimport "./styles.css";\n';
  let styles = '';
  names.forEach((name, i) => {
    files[`public/public ${name}.svg`] = image(`public ${name}`);
    files[`img/img ${name}.svg`] = image(`img ${name}`);
    files[`background ${name}.svg`] = image(`background ${name}`);
    files[`linked ${name}.css`] = `.l${i}{background:url("./background ${encode(name)}.svg#x")}`;
    files[`classic ${name}.js`] = `/* classic ${name} */`;
    head += `<link rel="stylesheet" href="/linked%20${encode(name)}.css">\n`;
    body += `<img src="/public%20${encode(name)}.svg"><img src="img/img%20${encode(name)}.svg?v=1">\n`;
    body += `<script src="/classic%20${encode(name)}.js"></script>\n`;
  });
  importable.forEach((name, i) => {
    files[`src/asset ${name}.svg`] = image(`asset ${name}`);
    files[`src/style ${name}.svg`] = image(`style ${name}`);
    files[`src/lazy ${name}.js`] =
      `import "./lazy.css"; export const id = ${JSON.stringify(name)};`;
    script += `import u${i} from ${JSON.stringify(`./asset ${name}.svg`)}; urls.push(u${i});\n`;
    script += `import(${JSON.stringify(`./lazy ${name}.js`)}).then((m) => console.log('lazy', m.id));\n`;
    styles += `.s${i}{background:url("./style ${encode(name)}.svg")}\n`;
  });
  files['src/lazy.css'] = '.lazy{}';
  files['src/styles.css'] = styles;
  files['src/시작 100%.js'] = `${script}console.log('urls', ...urls);`;
  files['index.html'] =
    `<!doctype html><html><head><title>x</title>${head}</head><body>${body}` +
    `<script type="module" src="/src/시작%20100%25.js"></script></body></html>`;
  return files;
}

/** Everything that a browser loads for the page and its stylesheets. */
async function load(port: number) {
  const page = `http://localhost:${port}/`;
  const html = await (await fetch(page)).text();
  const found: string[] = [];
  const scripts: string[] = [];
  const read = async (address: string, from: string) => {
    const url = new URL(address, from);
    const response = await fetch(url);
    expect([address, response.status]).toEqual([address, 200]);
    const text = await response.text();
    if (url.pathname.endsWith('.svg')) found.push(idOf(text));
    if (url.pathname.endsWith('.js')) scripts.push(text);
    if (!url.pathname.endsWith('.css')) return;
    for (const [, asset] of text.matchAll(/url\("([^"]*)"\)/g)) await read(asset!, url.href);
  };
  for (const [, address] of html.matchAll(/ (?:src|href)="([^"]*)"/g)) await read(address!, page);
  return { found, scripts, read };
}

const ids = (kind: string, list = names) => list.map((name) => `${kind} ${name}`);

for (const [name, cli] of clis) {
  describe(`file names in URLs: ${name}`, () => {
    test('dev finds every file the page, its styles and its scripts name', async () => {
      const port = await start(cli, ['dev', '.'], await fixtureOf(app()));
      const { found, scripts, read } = await load(port);
      expect(found).toEqual(
        expect.arrayContaining([...ids('public'), ...ids('img'), ...ids('background')]),
      );
      // The native server does not link the styles that a script imports.
      if (name !== 'native')
        expect(found).toEqual(expect.arrayContaining(ids('style', importable)));
      for (const id of ids('classic')) expect(scripts.join()).toContain(`/* ${id} */`);

      const bundle = scripts.find((code) => code.includes('__zntc_modules'))!;
      const printed: string[][] = [];
      const console = { log: (...line: string[]) => printed.push(line) };
      runInNewContext(bundle, { console, setTimeout });
      while (printed.length <= importable.length) await new Promise((done) => setTimeout(done, 10));
      found.length = 0;
      for (const url of printed.find(([kind]) => kind === 'urls')!.slice(1)) {
        await read(url, `http://localhost:${port}/`);
      }
      expect(found).toEqual(ids('asset', importable));
      const lazy = printed.filter(([kind]) => kind === 'lazy').map(([, id]) => id);
      expect(lazy.sort()).toEqual([...importable].sort());
    }, 30_000);

    test('build writes addresses that lead to the files', async () => {
      const dir = await fixtureOf(app());
      const [bin, ...first] = cli;
      execFileSync(bin!, [...first, 'build', '.', '--base', '.'], { cwd: dir, stdio: 'pipe' });
      const port = await start(cli, ['preview', 'dist'], dir);
      const { found, scripts, read } = await load(port);
      const expected = ['public', 'img', 'background'].flatMap((kind) => ids(kind));
      expect(found).toEqual(expect.arrayContaining([...expected, ...ids('style', importable)]));
      for (const id of ids('classic')) expect(scripts.join()).toContain(`/* ${id} */`);

      // The chunks import one another by name, on Node as in a browser.
      const dist = join(dir, 'dist');
      writeFileSync(join(dist, 'package.json'), '{"type":"module"}');
      const entry = readdirSync(dist).find((file) => /^시작.*\.js$/.test(file.normalize('NFC')))!;
      const lines = execFileSync('node', [entry], { cwd: dist, encoding: 'utf8' })
        .trim()
        .split('\n');
      const lazy = lines.filter((line) => line.startsWith('lazy ')).map((line) => line.slice(5));
      expect(lazy.sort()).toEqual([...importable].sort());
      found.length = 0;
      const urls = lines.find((line) => line.startsWith('urls '))!;
      for (const [, url] of urls.matchAll(/(\.\/.*?\.svg)/g)) {
        await read(url!, `http://localhost:${port}/`);
      }
      expect(found).toEqual(ids('asset', importable));
    }, 30_000);

    test('a path is decoded once, and an escape cannot leave the directory', async () => {
      const dir = await fixtureOf({
        'secret.txt': 'SECRET',
        'app/.env': 'SECRET',
        'app/node_modules/x.txt': 'x',
        'app/index.html': 'PAGE',
        'app/a b.txt': 'space',
        'app/a%20b.txt': 'percent',
        'app/하위/가 나.txt': 'composed',
        [`app/${'다라'.normalize('NFD')}.txt`]: 'decomposed',
        'app/plain.txt': 'plain',
      });
      const port = await start(cli, ['--serve', '.'], join(dir, 'app'));
      const decomposed = encode('다라'.normalize('NFD'));
      for (const [path, content] of [
        ['/a%20b.txt', 'space'],
        ['/a%2520b.txt', 'percent'],
        ['/%70lain.txt?%', 'plain'],
        [`/${encode('하위')}/${encode('가 나')}.txt`, 'composed'],
        [`/${decomposed}.txt`, 'decomposed'],
        // The file system of macOS takes both forms for one name.
        ...(process.platform === 'darwin'
          ? [
              [`/${encode('다라')}.txt`, 'decomposed'],
              [
                `/${encode('하위'.normalize('NFD'))}/${encode('가 나'.normalize('NFD'))}.txt`,
                'composed',
              ],
            ]
          : []),
      ] as const) {
        expect([path, await request(port, path!)]).toEqual([path, { status: 200, body: content }]);
      }
      for (const path of [
        '/%2eenv',
        '/%2E%65nv',
        '/.env%2e',
        '/%2e%2e/secret.txt',
        '/..%2fsecret.txt',
        '/%2e%2e%2fsecret.txt',
        '/%2e%2e%5csecret.txt',
        '/%252e%252e/secret.txt',
        '/%252e%252e%252fsecret.txt',
        '/node_modules/..%2f..%2fsecret.txt',
        '/node_modules/%2e%2e%2f%2e%2e%2fsecret.txt',
        '/node_modules/%252e%252e/%252e%252e/secret.txt',
        '/.env%00',
        '/.env%00.txt',
        '/plain.txt%00',
        '/x%2f..%2f.env',
      ]) {
        const { status, body } = await request(port, path);
        expect([path, [403, 404].includes(status), body.includes('SECRET')]).toEqual([
          path,
          true,
          false,
        ]);
      }
      // Cut off, not hexadecimal, not UTF-8, and UTF-8 in more bytes than needed.
      for (const path of [
        '/%',
        '/%2',
        '/%zz',
        '/%ff',
        '/%ed%95',
        '/%c0%ae%c0%ae/secret.txt',
        '/%c0%af',
        '/%e0%80%ae%e0%80%ae/secret.txt',
      ]) {
        expect([path, (await request(port, path)).status]).toEqual([path, 400]);
      }
      expect((await request(port, '/plain.txt')).status).toBe(200);
    });

    test('the base and a proxy rule are compared with the decoded path', async () => {
      const seen: string[] = [];
      const backend = createServer((message, response) => {
        seen.push(message.url!);
        response.end('backend');
      });
      await new Promise<void>((done) => backend.listen(0, '127.0.0.1', done));
      try {
        const target = `http://127.0.0.1:${(backend.address() as AddressInfo).port}`;
        const dir = await fixtureOf({ 'dist/index.html': 'PAGE', 'dist/a b.txt': 'space' });
        const args = ['preview', 'dist', '--base', '/앱/'];
        for (const prefix of ['/서버', '/api']) args.push('--proxy', `${prefix}=${target}`);
        const port = await start(cli, args, dir);
        const base = `/${encode('앱')}/`;
        expect((await request(port, `${base}a%20b.txt`)).body).toBe('space');
        expect((await request(port, base)).body).toBe('PAGE');
        // The backend gets the rest as it was sent, also when it is not UTF-8.
        for (const [prefix, rest] of [
          [`/${encode('서버')}`, '/a%2Fb%20c?d=%20'],
          ['/%61pi', '/x'],
          ['/api', '/%E9t%E9'],
        ]) {
          expect((await request(port, prefix! + rest)).body).toBe('backend');
          expect(seen.at(-1)!.endsWith(rest!)).toBe(true);
        }
      } finally {
        backend.close();
      }
    });

    test('a source map comment leads to the map', async () => {
      const dir = await fixtureOf({ '한글 100%.ts': 'let x: number = 1; console.log(x);' });
      const [bin, ...first] = cli;
      for (const bundle of [[], ['--bundle']]) {
        const out = join(dir, bundle.length > 0 ? '묶음 100%.js' : '변환 100%.js');
        const args = [...bundle, '한글 100%.ts', '-o', out, '--sourcemap'];
        execFileSync(bin!, [...first, ...args], { cwd: dir, stdio: 'pipe' });
        const code = await Bun.file(out).text();
        const address = /sourceMappingURL=(\S+)$/m.exec(code)![1]!;
        expect(existsSync(fileURLToPath(new URL(address, pathToFileURL(out))))).toBe(true);
      }
    });
  });
}

test('an application route may contain an escaped separator', async () => {
  const dir = await fixtureOf({ 'dist/index.html': 'PAGE' });
  const port = await start(clis[1][1], ['preview', 'dist', '--spa-fallback'], dir);
  for (const path of ['/user/a%2Fb', `/${encode('글')}/1`]) {
    expect([path, await request(port, path)]).toEqual([path, { status: 200, body: 'PAGE' }]);
  }
});
