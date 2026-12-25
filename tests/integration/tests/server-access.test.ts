import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { spawn, type ChildProcess } from 'node:child_process';
import { symlinkSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import type { AddressInfo } from 'node:net';
import { connect } from 'node:net';
import { join } from 'node:path';
import { runInNewContext } from 'node:vm';

import { findFreePort, waitForServer } from '@zntc/test-helpers';

import { createFixture, killAndWait, ZNTC_BIN, ZNTC_JS_CLI } from './helpers';

// The development servers can be reached by every website that the developer visits.
// fetch() rewrites addresses and does not send every header, so requests are written
// to the socket.

interface Reply {
  status: number;
  headers: Record<string, string>;
  body: string;
}

function send(
  port: number,
  path: string,
  headers: Record<string, string> = {},
  method = 'GET',
): Promise<Reply> {
  const all = { Host: `localhost:${port}`, Connection: 'close', ...headers };
  return new Promise((resolve, reject) => {
    const socket = connect(port, 'localhost', () => {
      const lines = Object.entries(all).map(([name, value]) => `${name}: ${value}\r\n`);
      socket.write(`${method} ${path} HTTP/1.1\r\n${lines.join('')}\r\n`);
    });
    let received = '';
    const parse = (): Reply | null => {
      const end = received.indexOf('\r\n\r\n');
      if (end < 0) return null;
      const [first, ...rest] = received.slice(0, end).split('\r\n');
      const pairs = rest.map((line) => line.split(/:\s*(.*)/s).slice(0, 2));
      return {
        status: Number(first!.split(' ')[1]),
        headers: Object.fromEntries(pairs.map(([name, value]) => [name!.toLowerCase(), value])),
        body: received.slice(end + 4),
      };
    };
    const finish = (reply: Reply | null) => {
      socket.destroy();
      if (reply) resolve(reply);
      else reject(new Error(`no response to ${path}`));
    };
    socket.setEncoding('latin1');
    socket.on('data', (chunk) => {
      received += chunk;
      const reply = parse();
      if (!reply) return;
      const { 'content-length': length, 'content-type': type } = reply.headers;
      const stays = reply.status === 101 || type === 'text/event-stream';
      if (stays || (length && reply.body.length >= Number(length))) finish(reply);
    });
    socket.on('close', () => finish(parse()));
    socket.on('error', () => finish(parse()));
  });
}

const upgrade = {
  Connection: 'Upgrade',
  Upgrade: 'websocket',
  'Sec-WebSocket-Key': 'dGhlIHNhbXBsZSBub25jZQ==',
  'Sec-WebSocket-Version': '13',
};
/** What a browser adds to `<script src>` in a page of another website. */
const foreignScript = {
  'Sec-Fetch-Site': 'cross-site',
  'Sec-Fetch-Mode': 'no-cors',
  'Sec-Fetch-Dest': 'script',
};

const servers = [
  ['native', [ZNTC_BIN]],
  ['node', ['node', ZNTC_JS_CLI]],
  ['bun', ['bun', ZNTC_JS_CLI]],
] as const;

const page = '<!doctype html><title>x</title><script type="module" src="./main.js"></script>';

for (const [name, command] of servers) {
  describe(`server access: ${name}`, () => {
    let fixture: Awaited<ReturnType<typeof createFixture>>;
    const running: ChildProcess[] = [];
    const start = async (args: string[], cwd = 'app') => {
      const port = await findFreePort();
      const [bin, ...first] = command;
      const proc = spawn(bin, [...first, ...args, '--port', String(port)], {
        cwd: join(fixture.dir, cwd),
        stdio: 'ignore',
      });
      running.push(proc);
      await waitForServer(port);
      return port;
    };
    let files: number;

    beforeAll(async () => {
      fixture = await createFixture({
        'app/index.html': page,
        'app/main.js': 'import { dep } from "./dep.js"; console.log(dep);',
        'app/dep.js': 'export const dep = "SOURCE";',
        'app/.env': 'SECRET',
        'app/.env.local': 'SECRET',
        'app/sub/.env': 'SECRET',
        'app/.envrc': 'SECRET',
        'app/.npmrc': 'SECRET',
        'app/.yarnrc.yml': 'SECRET',
        'app/server.pem': 'SECRET',
        'app/server.key': 'SECRET',
        'app/server.crt': 'SECRET',
        'app/.git/config': 'SECRET',
        'app/zntc.config.json': '{"define":{"SECRET":"1"}}',
        'app/zntc.config.production.ts': 'export default "SECRET"',
        'app/.well-known/security.txt': 'CONTACT',
        'app/node_modules/.keep': '',
        'package/style.css': '.package{}',
        'package/.env': 'SECRET',
        'outside/secret.txt': 'SECRET',
        'secret.txt': 'SECRET',
        'dist/index.html': '<title>built</title>',
        'dist/.env': 'SECRET',
        'dist/.well-known/assetlinks.json': '[]',
      });
      const link = (target: string, path: string) =>
        symlinkSync(join(fixture.dir, target), join(fixture.dir, 'app', path), 'junction');
      const linkFile = (target: string, path: string) =>
        symlinkSync(target, join(fixture.dir, 'app', path));
      linkFile('.env', 'notes.txt');
      linkFile('server.key', 'readme');
      linkFile('../secret.txt', 'outside.txt');
      linkFile('dep.js', 'alias.js');
      link('app/.git', 'repository');
      link('outside', 'shared');
      link('package', 'node_modules/package');
      files = await start(['--serve', '.', '--allowed-hosts=a.example,.b.example']);
    });

    afterAll(async () => {
      await Promise.all(running.map(killAndWait));
      await fixture?.cleanup();
    });

    test('keeps private files and what lies outside to itself', async () => {
      for (const path of [
        '/.env',
        '/.env.local',
        '/.ENV',
        '/.env/',
        '/.env.',
        '/.env?x=1',
        '/./.env',
        '//.env',
        '/sub/.env',
        '/.envrc',
        '/.NPMRC',
        '/.yarnrc.yml',
        '/%2eenv',
        '/%2Egit/config',
        '/server%2epem',
        '/server.pem',
        '/server.KEY',
        '/server.crt',
        '/.env%20',
        '/.git/config',
        '/.Git/config',
        '/.git',
        '/zntc.config.json',
        '/ZNTC.config.production.ts',
        '/notes.txt',
        '/readme',
        '/repository/config',
        '/outside.txt',
        '/shared/secret.txt',
        '/node_modules/package/.env',
      ]) {
        const { status, body } = await send(files, path);
        expect([path, status]).toEqual([path, 403]);
        expect(body).toContain('never');
      }
      for (const path of [
        '/.env%00',
        '/.env%3Fx',
        '/.git%2fconfig',
        '/sub/../.env',
        '/sub/%2e%2e/.env',
        '/../secret.txt',
        '/%2e%2e/secret.txt',
        '/..%2fsecret.txt',
        '/%2e%2e%2fsecret.txt',
        '/..%5csecret.txt',
        '/..\\secret.txt',
        '/sub/..%2f..%2fsecret.txt',
        '/' + join(fixture.dir, 'secret.txt'),
        // macOS takes the Kelvin sign for a k.
        '/server.\u212aey',
        '/server.%E2%84%AAey',
      ]) {
        const { status, body } = await send(files, path);
        expect([path, status >= 400, body.includes('SECRET')]).toEqual([path, true, false]);
      }
    });

    test('still serves everything else', async () => {
      for (const [path, content] of [
        ['/', '<title>x</title>'],
        ['/main.js', 'console.log(dep)'],
        ['/alias.js', 'SOURCE'],
        ['/.well-known/security.txt', 'CONTACT'],
        ['/node_modules/package/style.css', '.package{}'],
      ] as const) {
        const { status, body } = await send(files, path);
        expect([path, status]).toEqual([path, 200]);
        expect(body).toContain(content);
      }
    });

    test('answers only to its own names', async () => {
      for (const host of [
        'localhost',
        'LOCALHOST:80',
        'localhost.',
        'app.localhost:80',
        '127.0.0.1',
        '192.168.0.9:80',
        '[::1]:80',
        'a.example',
        'b.example:80',
        'x.B.example',
      ]) {
        expect([host, (await send(files, '/', { Host: host })).status]).toEqual([host, 200]);
      }
      for (const host of [
        'evil.example',
        'evil.example:80',
        'localhost.evil.example',
        '127.0.0.1.evil.example',
        'xlocalhost',
        'x.a.example',
        'xb.example',
        'localhost@evil.example',
      ]) {
        const { status, body } = await send(files, '/main.js', { Host: host });
        expect([host, status]).toEqual([host, 403]);
        expect(body).toContain('--allowed-hosts=');
        expect(body).not.toContain('console.log');
      }
      const { body } = await send(files, '/', { Host: 'evil.example:80' });
      expect(body).toContain('--allowed-hosts=evil.example ');
    });

    test('lets only pages of this machine read a response', async () => {
      const lan = { Host: '192.168.0.9:80' };
      for (const [origin, headers] of [
        [`http://localhost:${files}`, {}],
        ['http://localhost:3000', {}],
        ['https://app.localhost', {}],
        ['http://127.0.0.1:3000', {}],
        ['http://[::1]:3000', {}],
        ['http://192.168.0.9:3000', lan],
        ['https://a.example', {}],
        ['https://x.b.example:8443', {}],
      ] as const) {
        const reply = await send(files, '/main.js', { ...headers, Origin: origin });
        expect(reply.headers['access-control-allow-origin']).toBe(origin);
        expect(reply.headers['vary']).toBe('Origin');
      }
      for (const [origin, headers] of [
        ['https://evil.example', {}],
        ['http://localhost.evil.example', {}],
        ['http://evil.example/localhost', {}],
        // A website can live at a bare address.
        ['http://203.0.113.5', {}],
        ['http://192.168.0.7', lan],
        ['null', {}],
      ] as const) {
        const reply = await send(files, '/main.js', { ...headers, Origin: origin });
        expect([origin, reply.status]).toEqual([origin, 200]);
        expect(reply.headers['access-control-allow-origin']).toBeUndefined();
        expect(reply.headers['vary']).toBe('Origin');
      }
      const plain = await send(files, '/main.js');
      expect(plain.headers['access-control-allow-origin']).toBeUndefined();
    });

    test('keeps the bundle and the HMR socket from other websites', async () => {
      const port = await start(['dev', '.']);
      const bundle = await send(port, '/bundle.js');
      expect(bundle.status).toBe(200);
      // Without CORS a page can still run the bundle, and watch it from the inside.
      const evil = { sources: [] as string[], console: { log() {} }, setTimeout() {} };
      const spy = `const { keys } = Object;
        Object.keys = (value) => (sources.push(...keys(value).map((key) => String(value[key]))), keys(value));`;
      const code = await (await fetch(`http://localhost:${port}/bundle.js`)).text();
      runInNewContext(`${spy}\n${code}`, evil);
      expect(evil.sources.join()).toContain('SOURCE');

      for (const [headers, status] of [
        [foreignScript, 403],
        [{ ...foreignScript, Referer: 'https://evil.example/' }, 403],
        [{ ...foreignScript, Referer: 'http://203.0.113.5/' }, 403],
        [{ ...foreignScript, Origin: 'https://evil.example' }, 403],
        [{ ...foreignScript, Referer: 'http://127.0.0.1:3000/' }, 200],
        [{ ...foreignScript, 'Sec-Fetch-Site': 'same-site' }, 200],
        [{ ...foreignScript, 'Sec-Fetch-Site': 'same-origin' }, 200],
      ] as const) {
        expect((await send(port, '/bundle.js', headers)).status).toBe(status);
      }
      // A link on another website opens the page as usual.
      const link = { 'Sec-Fetch-Site': 'cross-site', 'Sec-Fetch-Dest': 'document' };
      expect((await send(port, '/', { ...link, Referer: 'https://evil.example/' })).status).toBe(
        200,
      );

      for (const [headers, status] of [
        [{}, 101],
        [{ Origin: `http://localhost:${port}` }, 101],
        [{ Origin: 'http://192.168.0.9:80', Host: '192.168.0.9:80' }, 101],
        [{ Origin: 'https://evil.example' }, 403],
        [{ Origin: 'http://203.0.113.5' }, 403],
        [{ Origin: 'null' }, 403],
        [{ Origin: 'http://evil.example', Host: 'evil.example' }, 403],
      ] as const) {
        const reply = await send(port, '/__hmr', { ...upgrade, ...headers });
        expect([headers, reply.status]).toEqual([headers, status]);
      }
      expect((await send(port, '/.env')).status).toBe(403);
    }, 30_000);

    test('preview serves .well-known and no environment files', async () => {
      const port = await start(['preview', 'dist', '--allowed-hosts', 'a.example'], '.');
      const wellKnown = await send(port, '/.well-known/assetlinks.json', { Host: 'a.example' });
      expect([wellKnown.status, wellKnown.body.includes('[]')]).toEqual([200, true]);
      expect((await send(port, '/.env')).status).toBe(403);
      expect((await send(port, '/', { Host: 'evil.example' })).status).toBe(403);
    });

    test('a request cannot choose where the proxy sends it', async () => {
      const reached: string[] = [];
      const listen = async (label: string) => {
        const server = createServer((request, response) => {
          reached.push(label);
          response.end(label);
        });
        await new Promise<void>((done) => server.listen(0, '127.0.0.1', done));
        return server;
      };
      const [backend, other] = [await listen('backend'), await listen('other')];
      const portOf = (server: typeof backend) => (server.address() as AddressInfo).port;
      try {
        const target = `http://127.0.0.1:${portOf(backend)}`;
        const port = await start(['--serve', '.', '--proxy', `/api=${target}`]);
        expect((await send(port, '/api/users')).body).toContain('backend');
        await send(port, `/api@127.0.0.1:${portOf(other)}/`);
        const foreign = await send(port, '/api/users', { Host: 'evil.example' });
        expect(foreign.status).toBe(403);
        expect(reached).not.toContain('other');
        expect(reached.length).toBeLessThanOrEqual(2);

        const open = await start(['--serve', '.', '--proxy', '/api=http://127.0.0.1']);
        await send(open, `/api:${portOf(other)}/`);
        expect(reached).not.toContain('other');
      } finally {
        backend.close();
        other.close();
      }
    });

    if (name === 'native') {
      test('the event stream and the control API check the page as well', async () => {
        const evil = { Origin: 'https://evil.example' };
        const own = { Origin: 'http://localhost:3000' };
        for (const [path, headers, method, status] of [
          ['/sse/events', {}, 'GET', 200],
          ['/sse/events', own, 'GET', 200],
          ['/sse/events', evil, 'GET', 403],
          ['/reset-cache', {}, 'POST', 200],
          ['/reset-cache', evil, 'POST', 403],
          ['/reset-cache', { 'Sec-Fetch-Site': 'cross-site' }, 'GET', 403],
        ] as const) {
          const reply = await send(files, path, headers, method);
          expect([path, headers, reply.status]).toEqual([path, headers, status]);
        }
      });
    } else {
      test('server.allowedHosts of the configuration allows more hosts', async () => {
        const config = join(fixture.dir, 'dist', 'zntc.config.json');
        writeFileSync(config, '{"server":{"allowedHosts":["a.example",".b.example"]}}');
        const fromConfig = await start(['--serve', '.'], 'dist');
        const fromFlag = await start(['--serve', '.', '--allowed-hosts=c.example'], 'dist');
        for (const [port, host, status] of [
          [fromConfig, 'a.example', 200],
          [fromConfig, 'x.b.example', 200],
          [fromConfig, 'c.example', 403],
          [fromFlag, 'c.example', 200],
          [fromFlag, 'a.example', 403],
        ] as const) {
          expect([host, (await send(port, '/', { Host: host })).status]).toEqual([host, status]);
        }
      });

      test('a malformed request does not end the server', async () => {
        const port = await start(['dev', '.']);
        for (const [path, headers] of [
          ['//', {}],
          ['/%', {}],
          ['/__zntc_hmr_map/%', {}],
          ['/', { Host: '[' }],
          ['http://[/', {}],
          ['//', upgrade],
        ] as const) {
          await send(port, path, headers).catch(() => {});
          expect([path, (await send(port, '/')).status]).toEqual([path, 200]);
        }
      });
    }
  });
}
