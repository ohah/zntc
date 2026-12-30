// As with disk-cache-same-output, a committed native build is needed for disk caching.
import { expect, test } from 'bun:test';
import { buildAppSync, init, type AppBuildOptions } from '@zntc/core';
import { readFileSync, readdirSync, statSync, writeFileSync, unlinkSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture } from './helpers';

init();

const page =
  '<!doctype html><html><head></head><body><script type="module" src="/main.js"></script></body></html>';

test('app page cache rechecks source, resolution, options, assets, and publication', async () => {
  const { dir, cleanup } = await createFixture({
    'index.html': page,
    'main.js':
      "import value from './answer'; import './main.css'; console.log(value, MODE); import('./lazy.js')",
    'answer.js': "export default 'js-value'",
    'main.css': '.box { background: url("./image.png"); }',
    'image.png': 'first-image',
    'lazy.js': "console.log('first-lazy')",
  });
  try {
    const cacheDir = join(dir, 'cache');
    const output = (cache: boolean, options: AppBuildOptions = {}) => {
      const outdir = join(dir, cache ? 'warm' : 'cold');
      buildAppSync({
        root: dir,
        outdir,
        clean: true,
        publicDir: false,
        sourcemap: true,
        define: { MODE: '"first"' },
        ...options,
        ...(cache ? { cacheDir } : {}),
      });
      const files = readdirSync(outdir, { recursive: true, withFileTypes: true }).filter((x) =>
        x.isFile(),
      );
      return Object.fromEntries(
        files.map((file) => {
          const name = join(file.parentPath, file.name);
          return [name.slice(outdir.length), readFileSync(name).toString('base64')];
        }),
      );
    };
    const reference = output(false);
    expect(output(true)).toEqual(reference);
    const slot = readdirSync(cacheDir, { recursive: true }).find((file) =>
      file.endsWith('latest-v1'),
    );
    expect(slot).toBeDefined();
    const file = join(cacheDir, slot!);
    const before = statSync(file, { bigint: true });
    expect(output(true)).toEqual(reference);
    // An atomic replacement on every invocation would hide a perpetual miss.
    expect(statSync(file, { bigint: true }).ino).toBe(before.ino);
    const original = readFileSync(file);
    const damaged = Buffer.from(original);
    damaged[damaged.length - 1] ^= 1;
    writeFileSync(file, damaged);
    expect(output(true)).toEqual(reference);
    expect(readFileSync(file)).toEqual(original);
    let previous = reference;
    function compare(options: AppBuildOptions = {}) {
      const expected = output(false, options);
      expect(expected).not.toEqual(previous);
      expect(output(true, options)).toEqual(expected);
      expect(output(true, options)).toEqual(expected);
      previous = expected;
    }
    // A higher priority extension appears without modifying a previously loaded file.
    writeFileSync(join(dir, 'answer.ts'), "export default 'ts-value'");
    compare();
    unlinkSync(join(dir, 'answer.ts'));
    compare();
    writeFileSync(join(dir, 'lazy.js'), "console.log('other-lazy')");
    compare();
    writeFileSync(join(dir, 'image.png'), 'other-image');
    compare();
    writeFileSync(join(dir, 'main.css'), '.box { color: red }');
    compare();
    compare({ define: { MODE: '"second"' } });
    compare({ sourcemap: false });
    // HTML is rendered from current input even on a chunk cache hit.
    writeFileSync(join(dir, 'index.html'), page.replace('<body>', '<body>new page'));
    compare({ sourcemap: false });
    writeFileSync(join(dir, 'lazy.js'), 'const = ;');
    expect(() => output(true)).toThrow();
  } finally {
    await cleanup();
  }
});

test('cache hits report live optional dependency warnings', async () => {
  const { dir, cleanup } = await createFixture({
    'index.html': page,
    'main.js': "try { console.log(require('./optional')) } catch {}",
  });
  try {
    const cacheDir = join(dir, 'cache');
    const build = () =>
      buildAppSync({
        root: dir,
        outdir: join(dir, 'dist'),
        clean: true,
        cacheDir,
        publicDir: false,
      });
    const cold = build();
    expect(cold.warnings.some((d) => d.text.includes('Optional dependency'))).toBe(true);
    const slot = readdirSync(cacheDir, { recursive: true }).find((file) =>
      file.endsWith('latest-v1'),
    );
    expect(slot).toBeDefined();
    const inode = () => statSync(join(cacheDir, slot!), { bigint: true }).ino;
    const first = inode();
    expect(build().warnings).toEqual(cold.warnings);
    expect(inode()).toBe(first);
    writeFileSync(join(dir, 'optional.js'), 'module.exports = 42');
    expect(build().warnings).toEqual([]);
    expect(inode()).not.toBe(first);
  } finally {
    await cleanup();
  }
});

test('a cached page follows live worker dependencies, errors and removed scripts', async () => {
  const { dir, cleanup } = await createFixture({
    'index.html': page,
    'main.js': "new Worker(new URL('./worker.js', import.meta.url), { type: 'module' });",
    'worker.js': "import { answer } from './answer'; self.postMessage(answer);",
    'answer.js': "export const answer = 'original'",
  });
  try {
    const cacheDir = join(dir, 'cache');
    function build(cached: boolean) {
      const outdir = join(dir, cached ? 'warm' : 'cold');
      buildAppSync({
        root: dir,
        outdir,
        clean: true,
        publicDir: false,
        sourcemap: true,
        minify: true,
        ...(cached ? { cacheDir } : {}),
      });
      return Object.fromEntries(
        readdirSync(outdir, { recursive: true, withFileTypes: true })
          .filter((entry) => entry.isFile())
          .map(({ parentPath, name }) => {
            const file = join(parentPath, name);
            return [file.slice(outdir.length), readFileSync(file).toString('base64')];
          }),
      );
    }
    const first = build(false);
    expect(build(true)).toEqual(first);
    const slot = readdirSync(cacheDir, { recursive: true }).find((file) =>
      file.endsWith('latest-v1'),
    );
    expect(slot).toBeDefined();
    const inode = () => statSync(join(cacheDir, slot!), { bigint: true }).ino;
    const before = inode();
    expect(build(true)).toEqual(first);
    expect(inode()).toBe(before);
    writeFileSync(join(dir, 'answer.ts'), "export const answer = 'priority'");
    const changed = build(false);
    expect(changed).not.toEqual(first);
    expect(build(true)).toEqual(changed);
    expect(inode()).not.toBe(before);
    expect(build(true)).toEqual(changed);
    writeFileSync(join(dir, 'answer.ts'), 'const = ;');
    expect(() => build(true)).toThrow();
    unlinkSync(join(dir, 'answer.ts'));
    expect(build(true)).toEqual(first);
    unlinkSync(join(dir, 'worker.js'));
    expect(() => build(true)).toThrow();
  } finally {
    await cleanup();
  }
});
