import { describe, expect, test } from 'bun:test';
import { existsSync, linkSync, mkdirSync, readFileSync, symlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

const files = {
  'entry.js': 'import { value } from "./dep.js"; console.log(value);',
  'dep.js': 'export const value = 42;',
  'out.js': 'ORIGINAL',
  'tsconfig.json': '{"extends":"./base.json"}',
  'base.json': '{"compilerOptions":{"strict":true}}',
  'zntc.config.json': '{}',
  'polyfill.js': 'console.log("init");',
};

for (const bin of ['zig', 'js'] as const) {
  describe(bin + ' output preflight', () => {
    test(
      'all input paths and duplicate outputs fail before touching the original files',
      { timeout: 30000 },
      async () => {
        const { dir, cleanup } = await createFixture(files);
        try {
          const run = (...args: string[]) =>
            runZntcInDir(dir, ['--bundle', 'entry.js', ...args], { bin });
          const cases = [
            ['-o', 'dep.js'],
            ['-o', 'missing/../entry.js'],
            ['-o', 'out.js', '--metafile=entry.js'],
            ['-o', 'out.js', '--metafile=out.js', '--allow-overwrite'],
            ['--splitting', '--outdir', '.'],
            ['-o', 'tsconfig.json'],
            ['-o', 'base.json'],
            ['-o', 'zntc.config.json'],
            ['--polyfill=polyfill.js', '-o', 'polyfill.js'],
          ];
          for (const args of cases) {
            const result = await run(...args);
            expect(result.exitCode, args.join(' ') + ' ' + result.stderr).not.toBe(0);
            for (const [name, contents] of Object.entries(files)) {
              expect(readFileSync(join(dir, name), 'utf8')).toBe(contents);
            }
          }
          const accepted = await run('-o', 'entry.js', '--allow-overwrite');
          expect(accepted.exitCode, accepted.stderr).toBe(0);
          expect(readFileSync(join(dir, 'entry.js'), 'utf8')).not.toBe(files['entry.js']);
        } finally {
          await cleanup();
        }
      },
    );

    test.skipIf(process.platform === 'win32')(
      'hardlinks, map symlinks and directory escapes cannot bypass preflight',
      { timeout: 30000 },
      async () => {
        const { dir, cleanup } = await createFixture(files);
        try {
          const run = (...args: string[]) =>
            runZntcInDir(dir, ['--bundle', 'entry.js', ...args], { bin });
          linkSync(join(dir, 'entry.js'), join(dir, 'hardlink.js'));
          symlinkSync(join(dir, 'entry.js'), join(dir, 'out.js.map'));
          expect((await run('-o', 'hardlink.js')).exitCode).not.toBe(0);
          expect((await run('-o', 'out.js', '--sourcemap')).exitCode).not.toBe(0);
          expect(readFileSync(join(dir, 'entry.js'), 'utf8')).toBe(files['entry.js']);
          expect(readFileSync(join(dir, 'out.js'), 'utf8')).toBe('ORIGINAL');
          mkdirSync(join(dir, 'dist'));
          mkdirSync(join(dir, 'external'));
          symlinkSync(join(dir, 'external'), join(dir, 'dist', 'alias'), 'dir');
          const escaped = await run(
            '--splitting',
            '--outdir',
            'dist',
            '--entry-names=alias/[name]',
            '--allow-overwrite',
          );
          expect(escaped.exitCode).not.toBe(0);
          expect(existsSync(join(dir, 'external', 'entry.js'))).toBe(false);
        } finally {
          await cleanup();
        }
      },
    );

    test(
      'resolver manifests, Worker scripts and stdout-only requests',
      { timeout: 30000 },
      async () => {
        const pkg = '{"main":"index.js"}';
        const { dir, cleanup } = await createFixture({
          'entry.js':
            'import "sample"; new Worker(new URL("./worker.js",import.meta.url),{type:"module"});',
          'worker.js': 'console.log("worker");',
          'node_modules/sample/package.json': pkg,
          'node_modules/sample/index.js': 'console.log(42);',
        });
        try {
          const run = (...args: string[]) =>
            runZntcInDir(dir, ['--bundle', 'entry.js', '--format=esm', ...args], { bin });
          const manifest = 'node_modules/sample/package.json';
          expect((await run('-o', manifest)).exitCode).not.toBe(0);
          expect(readFileSync(join(dir, manifest), 'utf8')).toBe(pkg);
          const stdout = await run('--metafile=meta.json');
          expect(stdout.exitCode).not.toBe(0);
          expect(stdout.stdout).toBe('');
          expect(existsSync(join(dir, 'meta.json'))).toBe(false);
          const ok = await run('--outdir', 'dist');
          expect(ok.exitCode, ok.stderr).toBe(0);
          const js = readFileSync(join(dir, 'dist/bundle.js'), 'utf8');
          const worker = js.match(/worker-[\da-f]+\.js/)?.[0];
          expect(worker).toBeDefined();
          expect(readFileSync(join(dir, 'dist', worker!), 'utf8')).toContain('worker');
        } finally {
          await cleanup();
        }
      },
    );
  });
}

test(
  'watch and buildSync both reject an entry alias, including an overwrite introduced during rebuild',
  { timeout: 30000 },
  async () => {
    const { watch, buildSync } = await import('../../../packages/core/index');
    const { dir, cleanup } = await createFixture(files);
    try {
      const entry = join(dir, 'entry.js');
      const opts = { entryPoints: [entry], outfile: entry, allowOverwrite: false };
      expect(() => buildSync(opts)).toThrow('would overwrite input file');
      const ready = Promise.withResolvers<string | undefined>();
      const handle = watch({
        ...opts,
        onReady(event) {
          ready.resolve(event.outputError);
        },
      });
      try {
        expect(await ready.promise).toContain('WouldOverwriteInput');
        expect(readFileSync(entry, 'utf8')).toBe(files['entry.js']);
      } finally {
        handle.stop();
      }
      const initial = Promise.withResolvers<void>();
      const rebuild = Promise.withResolvers<boolean>();
      const outfile = join(dir, 'out.js');
      const next = watch({
        ...opts,
        outfile,
        onReady() {
          initial.resolve();
        },
        onRebuild(e) {
          rebuild.resolve(e.success);
        },
      });
      try {
        await initial.promise;
        const good = readFileSync(outfile, 'utf8');
        await Bun.sleep(100);
        writeFileSync(entry, 'import "./out.js";console.log("never replace");');
        expect(await rebuild.promise).toBe(false);
        expect(readFileSync(outfile, 'utf8')).toBe(good);
      } finally {
        next.stop();
      }
    } finally {
      await cleanup();
    }
  },
);

for (const bin of ['zig', 'js'] as const) {
  test(bin + ' protects malformed extends during bundled and single-file builds', async () => {
    const { dir, cleanup } = await createFixture({
      'nested/entry.ts': 'const value: number = 1; console.log(value);',
      'nested/tsconfig.json': '{"extends":"./base.json"}',
      'nested/base.json': '{bad json',
    });
    try {
      const entry = join(dir, 'nested', 'entry.ts');
      const base = join(dir, 'nested', 'base.json');
      for (const prefix of [[], ['--bundle']]) {
        const r = await runZntcInDir(dir, [...prefix, entry, '-o', base], { bin });
        expect(r.exitCode, r.stderr).not.toBe(0);
        expect(readFileSync(base, 'utf8')).toBe('{bad json');
      }
    } finally {
      await cleanup();
    }
  });

  test(bin + ' refuses dangerous app clean and a late public asset alias', async () => {
    const html = '<script type="module" src="./entry.js"></script>';
    const { dir, cleanup } = await createFixture({
      'index.html': html,
      'entry.js': 'console.log(1)',
      'dist/index.html': 'KEEP HTML',
      'public/icon.svg': '<svg/>',
      'dist/unrelated': 'KEEP ME',
    });
    try {
      const build = (...opts: string[]) => runZntcInDir(dir, ['build', '.', ...opts], { bin });
      expect((await build('--outdir', '.', '--clean')).exitCode).not.toBe(0);
      expect(readFileSync(join(dir, 'index.html'), 'utf8')).toBe(html);
      if (process.platform !== 'win32') {
        linkSync(join(dir, 'entry.js'), join(dir, 'dist/icon.svg'));
        expect((await build('--outdir', 'dist', '--clean')).exitCode).not.toBe(0);
        expect(readFileSync(join(dir, 'entry.js'), 'utf8')).toBe('console.log(1)');
        expect(readFileSync(join(dir, 'dist/index.html'), 'utf8')).toBe('KEEP HTML');
        expect(readFileSync(join(dir, 'dist/unrelated'), 'utf8')).toBe('KEEP ME');
      }
    } finally {
      await cleanup();
    }
  });
}

test('directory transpilation rejects two sources sharing one destination before writing', async () => {
  const { dir, cleanup } = await createFixture({
    'src/a.ts': 'console.log(1);',
    'src/a.tsx': 'console.log(2);',
    'dist/a.js': 'OLD',
  });
  try {
    const result = await runZntcInDir(dir, ['src', '--outdir', 'dist', '--sourcemap'], {
      bin: 'zig',
    });
    expect(result.exitCode).not.toBe(0);
    expect(result.stderr).toContain('OutputPathCollision');
    expect(readFileSync(join(dir, 'dist/a.js'), 'utf8')).toBe('OLD');
    expect(existsSync(join(dir, 'dist/a.js.map'))).toBe(false);
  } finally {
    await cleanup();
  }
});

test('multi-format CJS skips virtual helpers but protects real dependencies before either write', async () => {
  const { build } = await import('../../../packages/core/index');
  const source = 'module.exports = 42;';
  const { dir, cleanup } = await createFixture({
    'entry.cjs': 'console.log(require("./dep.cjs"));',
    'dep.cjs': source,
    'first.mjs': 'ORIGINAL',
  });
  try {
    const entryPoints = [join(dir, 'entry.cjs')];
    const dep = join(dir, 'dep.cjs');
    const file = join(dir, 'first.mjs');
    const second = join(dir, 'second.cjs');
    const publish = (dest: string) =>
      build({
        entryPoints,
        output: [
          { format: 'esm', file },
          { format: 'cjs', file: dest },
        ],
      });
    await expect(publish(dep)).rejects.toThrow('would overwrite input file');
    expect(readFileSync(file, 'utf8')).toBe('ORIGINAL');
    expect(readFileSync(dep, 'utf8')).toBe(source);
    expect((await publish(second)).hasErrors).toBe(false);
    for (const output of [file, second]) expect(readFileSync(output, 'utf8')).toContain('42');
  } finally {
    await cleanup();
  }
});

test('an embedded NUL in a disk path is not a virtual module prefix', async () => {
  const { writeOutputArtifacts } = await import('../../../packages/core/index');
  const { dir, cleanup } = await createFixture(files);
  try {
    const outfile = join(dir, 'out.js');
    expect(() =>
      writeOutputArtifacts(
        [{ path: 'bundle.js', contents: new Uint8Array([42]) }],
        { entryPoints: [join(dir, 'entry.js')], outfile },
        'bundle.js',
        ['\0virtual', join(dir, 'dep.js') + '\0invalid'],
      ),
    ).toThrow('invalid input paths');
    expect(readFileSync(outfile, 'utf8')).toBe('ORIGINAL');
  } finally {
    await cleanup();
  }
});

test('multiple formats validate together and closeBundle runs after both writes', async () => {
  const { build } = await import('../../../packages/core/index');
  const { dir, cleanup } = await createFixture(files);
  try {
    const entryPoints = [join(dir, 'entry.js')];
    const file = join(dir, 'out.js');
    const second = join(dir, 'out.cjs');
    await expect(
      build({ entryPoints, output: [{ file }, { file, format: 'cjs' }] }),
    ).rejects.toThrow('OutputPathCollision');
    expect(readFileSync(file, 'utf8')).toBe('ORIGINAL');
    const observations: boolean[] = [];
    const result = await build({
      entryPoints,
      output: [{ file }, { file: second, format: 'cjs' }],
      plugins: [
        {
          name: 'observe',
          setup(b) {
            b.onCloseBundle(() => {
              observations.push(existsSync(second) && readFileSync(file, 'utf8') !== 'ORIGINAL');
            });
          },
        },
      ],
    });
    expect(result.errors).toEqual([]);
    expect(observations).toEqual([true, true]);
  } finally {
    await cleanup();
  }
});
