import { expect, test } from 'bun:test';
import { envToDefine } from '@zntc/core';
import { readFileSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:net';
import { join } from 'node:path';
import { createFixture, runZntcInDir, ZNTC_BIN, ZNTC_JS_CLI } from './helpers';

const comment = '<!-- <img src="/img.png"> -->';
const inlineScript = `<script>const text = '<img src="/img.png">'</script>`;
const files = {
  'index.html':
    '<title>[%BASE_URL%] %MODE% %PROD% %DEV% %SSR%</title>' +
    '<link rel="preload" as="style" href="/deep/nest/a.css?v">' +
    '<link rel="stylesheet" href="/deep/nest/a.css?v"><img src="/img.png?img#1">' +
    '<img srcset="/img.png 1x, /img.png?img#1 2x" src="/img.png">' +
    comment +
    inlineScript +
    `<p>keep /img.png?img#1</p><img src="/img.png?img#1"><img alt='src="/wrong.png"' src="/img.png">` +
    '<script type="module" src="/entry.js"></script>',
  'entry.js': 'console.log(JSON.stringify(["prefix",import.meta.env.BASE_URL,import.meta.env]));',
  'deep/nest/a.css': '.x{background:url("../bg.png?one#x")} .y{background:url("/public.png?v=1")}',
  'deep/bg.png': 'BACKGROUND',
  'deep/img.png': 'CSS IMAGE',
  'deep/public.png': 'CSS PUBLIC',
  'img.png': 'IMAGE',
  'public/public.png': 'PUBLIC',
};

test('public envToDefine accepts a literal base URL, including an empty string', () => {
  for (const value of ['', '.', 'app', '/demo/', 'https://cdn.example/']) {
    const defines = envToDefine({}, 'test', value);
    expect(JSON.parse(defines['import.meta.env']).BASE_URL).toBe(value);
    expect(defines['import.meta.env.BASE_URL']).toBe(JSON.stringify(value));
  }
});

for (const bin of ['zig', 'js'] as const) {
  test(
    bin + ' app build resolves raw bases once for HTML, JS and nested CSS',
    async () => {
      const fx = await createFixture(files);
      try {
        for (const [raw, base] of [
          ['.', ''],
          ['/', '/'],
          ['demo', '/demo/'],
          ['/demo/', '/demo/'],
        ] as const) {
          const args = ['build', '.', '--base', raw, '--clean'];
          const build = await runZntcInDir(fx.dir, args, { bin });
          expect(build.exitCode, build.stderr).toBe(0);
          const read = (name: string) => readFileSync(join(fx.dir, 'dist', name), 'utf8');
          const html = read('index.html');
          expect(html).toContain('<title>[' + base + '] production true false false</title>');
          expect(html.split('src="' + base + 'img.png?img#1"')).toHaveLength(3);
          expect(html).toContain('<p>keep /img.png?img#1</p>');
          expect(html).toContain(comment);
          expect(html).toContain(inlineScript);
          expect(html).toContain(`<img alt='src="/wrong.png"' src="${base}img.png">`);
          // Every attribute naming the same file keeps the same address.
          expect(html.split('href="' + base + 'deep/nest/a.css?v"')).toHaveLength(3);
          expect(html).toContain(`srcset="${base}img.png 1x, ${base}img.png?img#1 2x"`);
          const entry = html.match(/<script type="module" src="([^"]+)"/)?.[1];
          if (!entry) throw Error(html);
          expect(entry.startsWith(base)).toBe(true);
          expect(entry.slice(base.length)).toMatch(/^entry-[^/]+\.js$/);
          const result = Bun.spawnSync(['node', join(fx.dir, 'dist', entry.slice(base.length))]);
          expect(result.exitCode).toBe(0);
          const [label, direct, env] = JSON.parse(result.stdout.toString());
          expect([label, direct, env.BASE_URL]).toEqual(['prefix', base, base]);
          expect(env).toMatchObject({ MODE: 'production', PROD: true, DEV: false, SSR: false });
          const css = read('deep/nest/a.css');
          const prefix = base || '../../';
          expect(css).toContain('url("' + prefix + 'bg.png?one#x")');
          expect(css).toContain('url("' + prefix + 'public.png?v=1")');
          expect(read('bg.png')).toBe('BACKGROUND');
          expect(read('img.png')).toBe('IMAGE');
        }
      } finally {
        await fx.cleanup();
      }
    },
    20000,
  );
}

async function portNumber(): Promise<number> {
  const socket = createServer();
  return new Promise((resolve, reject) => {
    socket.once('error', reject);
    socket.listen(0, '127.0.0.1', () => {
      const { port } = socket.address() as { port: number };
      socket.close(() => resolve(port));
    });
  });
}

async function poll(url: string, marker: string) {
  const limit = Date.now() + 6000;
  let body = '';
  while (Date.now() < limit) {
    const response = await fetch(url, { signal: AbortSignal.timeout(1500) }).catch(() => null);
    if (response) {
      body = await response.text();
      if (response.ok && body.includes(marker)) return body;
    }
    await Bun.sleep(75);
  }
  throw Error(url + ' did not return ' + marker + ' in ' + body.slice(0, 300));
}

for (const [bin, raw, configured] of [
  ['zig', '.', false],
  ['zig', 'demo', false],
  ['js', '.', false],
  ['js', 'demo', false],
  ['js', 'demo', true],
] as const) {
  test(
    bin + ' dev serves assets under ' + raw + (configured ? ' via publicPath' : ''),
    async () => {
      const port = await portNumber();
      const fx = await createFixture(files);
      const base = raw === '.' ? '' : '/demo/';
      if (configured) {
        writeFileSync(join(fx.dir, 'zntc.config.json'), JSON.stringify({ publicPath: base }));
        writeFileSync(
          join(fx.dir, 'postcss.config.mjs'),
          "export default {plugins:[{postcssPlugin:'prefix',Once(root){root.append('.processed{color:red}')}}]}",
        );
      }
      const command = bin === 'zig' ? [ZNTC_BIN] : ['node', ZNTC_JS_CLI];
      const proc = Bun.spawn({
        cmd: [
          ...command,
          'dev',
          '.',
          '--host=127.0.0.1',
          '--port=' + port,
          ...(configured ? [] : ['--base', raw]),
        ],
        cwd: fx.dir,
        stdout: 'ignore',
        stderr: 'ignore',
      });
      const origin = 'http://127.0.0.1:' + port;
      const page = origin + (base || '/');
      try {
        const title = '<title>[' + base + '] development false true false</title>';
        const html = await poll(page, title);
        expect(html).toContain('src="' + base + 'bundle.js"');
        expect(html.split('href="' + base + 'deep/nest/a.css?v"')).toHaveLength(3);
        expect(html).toContain(`srcset="${base}img.png 1x, ${base}img.png?img#1 2x"`);
        expect(html.split('src="' + base + 'img.png?img#1"')).toHaveLength(3);
        expect(html).toContain('<p>keep /img.png?img#1</p>');
        expect(html).toContain(comment);
        expect(html).toContain(inlineScript);
        expect(html).toContain(`<img alt='src="/wrong.png"' src="${base}img.png">`);
        expect(html).toContain(
          bin === 'zig' ? '/__zntc_app_dev_client__' : '/__zntc_app_dev_hmr__',
        );
        const js = await poll(page + 'bundle.js?check', '"prefix", ' + JSON.stringify(base));
        expect(js).toContain('"BASE_URL": ' + JSON.stringify(base));
        const cssUrl = page + 'deep/nest/a.css?v';
        const prefix = base || '../../';
        const css = await poll(cssUrl, prefix + 'bg.png?one#x');
        if (configured) expect(css).toContain('.processed');
        expect(css).toContain(prefix + 'public.png?v=1');
        for (const [ref, value] of [
          ['bg.png?one#x', 'BACKGROUND'],
          ['public.png?v=1', 'PUBLIC'],
        ] as const) {
          expect(await poll(new URL(prefix + ref, cssUrl).href, value)).toBe(value);
        }
        expect(await poll(page + 'img.png?img', 'IMAGE')).toBe('IMAGE');
        expect((await fetch(origin + '/demox/bundle.js')).status).toBe(404);
        writeFileSync(
          join(fx.dir, 'deep/nest/a.css'),
          '.x{background:url("../bg.png?two#x")} .y{background:url("../img.png")} .z{background:url("../public.png")}',
        );
        const updated = await poll(cssUrl, prefix + 'bg.png?two#x');
        // A new CSS reference cannot take over the live HTML or public URL.
        for (const [stem, expected] of [
          ['img', 'IMAGE'],
          ['public', 'PUBLIC'],
        ] as const) {
          const name = updated.match(new RegExp(stem + '-[a-f0-9]{8}\\.png'))?.[0];
          if (!name) throw Error(updated);
          expect(updated).toContain(prefix + name);
          expect(await poll(page + name, 'CSS ' + expected)).toBe('CSS ' + expected);
          expect(await poll(page + stem + '.png', expected)).toBe(expected);
        }
        if (configured) expect(updated.match(/\.processed/g)).toHaveLength(1);
        expect(await poll(page, title)).toBe(html);
      } finally {
        proc.kill();
        await proc.exited;
        await fx.cleanup();
      }
    },
    20000,
  );
}
