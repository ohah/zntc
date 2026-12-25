import { describe, expect, test } from 'bun:test';
import { mkdirSync, readFileSync, symlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import {
  createFixture,
  createNdjsonTail,
  killAndWait,
  runZntcInDir,
  spawnWatchJson,
  waitForNdjsonLines,
} from './helpers';

const jsx = { jsx: 'react-jsx', jsxImportSource: 'preact' };
const paths = { '@lib/*': ['./src/lib/*'] };
const config = (compilerOptions: object, extended?: string | string[]) =>
  JSON.stringify({ extends: extended, compilerOptions });

const app = {
  'src/main.tsx': 'import { v } from "@lib/v"; console.log((<b />).from, v);',
  'src/lib/v.ts': 'export const v: string = "own";',
  'node_modules/preact/package.json': '{"name":"preact"}',
  'node_modules/preact/jsx-runtime.js': 'exports.jsx = (type) => ({ type, from: "preact" });',
};

async function bundle(
  bin: 'zig' | 'js',
  files: Record<string, string>,
  prepare: (dir: string) => void = () => {},
  entry = 'src/main.tsx',
) {
  const { dir, cleanup } = await createFixture({ ...app, ...files });
  try {
    prepare(dir);
    const built = await runZntcInDir(dir, ['--bundle', join(dir, entry), '-o', 'out.js'], { bin });
    const ran = Bun.spawnSync(['node', join(dir, 'out.js')]);
    return { ...built, printed: ran.stdout.toString().trim() + ran.stderr.toString().trim() };
  } finally {
    await cleanup();
  }
}

for (const bin of ['zig', 'js'] as const) {
  describe(`tsconfig extends (${bin})`, () => {
    const cases: Record<string, Record<string, string>> = {
      'a list, where a later config wins': {
        'tsconfig.json': config({}, ['./first.json', './second.json']),
        'first.json': config({ jsx: 'react', jsxImportSource: 'react', paths }),
        'second.json': config(jsx),
      },
      'a path without .json': {
        'tsconfig.json': config({ paths }, './config/base'),
        'config/base.json': config(jsx),
      },
      'a file of a scoped package': {
        'tsconfig.json': config({ paths }, '@tsconfig/node20/tsconfig.json'),
        'node_modules/@tsconfig/node20/package.json': '{"name":"@tsconfig/node20"}',
        'node_modules/@tsconfig/node20/tsconfig.json': config(jsx),
      },
      'the tsconfig.json of a package': {
        'tsconfig.json': config({ paths }, 'shared-config'),
        'node_modules/shared-config/tsconfig.json': config(jsx),
      },
      'the "tsconfig" field of a package': {
        'tsconfig.json': config({ paths }, 'shared-config'),
        'node_modules/shared-config/package.json': '{"tsconfig":"./strict"}',
        'node_modules/shared-config/strict.json': config(jsx),
      },
      'the "exports" of a package': {
        'tsconfig.json': config({ paths }, 'shared-config/web'),
        'node_modules/shared-config/package.json': '{"exports":{"./web":"./dist/web.json"}}',
        'node_modules/shared-config/dist/web.json': config(jsx),
      },
      'a config that extends another package': {
        'tsconfig.json': config({ paths }, 'outer/tsconfig.json'),
        'node_modules/outer/tsconfig.json': config({}, 'inner'),
        'node_modules/outer/node_modules/inner/tsconfig.json': config(jsx),
      },
    };
    for (const [name, files] of Object.entries(cases)) {
      test(name, async () => {
        const result = await bundle(bin, files);
        expect(result.exitCode, result.stderr).toBe(0);
        expect(result.stderr).not.toContain('ZNTC0200');
        expect(result.printed).toBe('preact own');
      });
    }

    test('paths belong to the file that declares them, ${configDir} to the one in use', async () => {
      const files = {
        'app/src/main.tsx': 'import a from "@own/v"; import b from "@shared/v"; console.log(a, b);',
        'app/src/v.ts': 'export default "own";',
        'app/tsconfig.json': config({}, '../config/base.json'),
        'config/base.json': config({
          paths: { '@own/*': ['${configDir}/src/*'], '@shared/*': ['./shared/*'] },
        }),
        'config/shared/v.ts': 'export default "shared";',
      };
      const result = await bundle(bin, files, undefined, 'app/src/main.tsx');
      expect(result.exitCode, result.stderr).toBe(0);
      expect(result.printed).toBe('own shared');
    });

    test.skipIf(process.platform === 'win32')('a linked package counts where it is', async () => {
      const files = {
        'tsconfig.json': config({ paths }, '@repo/config'),
        'packages/config/tsconfig.json': config({}, './more.json'),
        'packages/config/more.json': config({}, 'installed-there'),
        'packages/node_modules/installed-there/tsconfig.json': config(jsx),
      };
      const result = await bundle(bin, files, (dir) => {
        mkdirSync(join(dir, 'node_modules/@repo'), { recursive: true });
        symlinkSync('../../packages/config', join(dir, 'node_modules/@repo/config'));
      });
      expect(result.printed, result.stderr).toBe('preact own');
    });

    test('a config that cannot be used is a warning that names it', async () => {
      const files = {
        'tsconfig.json': config({ ...jsx, paths }, [
          './gone',
          'no-package/x',
          './bad.json',
          './loop.json',
        ]),
        'bad.json': '{ "compilerOptions": nope }',
        'loop.json': config({ jsx: 'react' }, './tsconfig.json'),
      };
      const result = await bundle(bin, files);
      expect(result.exitCode, result.stderr).toBe(0);
      expect(result.printed).toBe('preact own');
      const warnings = result.stderr.matchAll(
        /warning: .*?([\w.]+\.json): (.* extend.*|Extending .*)/g,
      );
      expect([...warnings].map(([, file, text]) => `${file}: ${text}`)).toEqual([
        'tsconfig.json: Cannot find the config "./gone" to extend, so its settings do not apply',
        'tsconfig.json: Cannot find the config "no-package/x" to extend, so its settings do not apply',
        'tsconfig.json: Cannot read the config "./bad.json" to extend, so its settings do not apply (invalid JSON)',
        'loop.json: Extending "./tsconfig.json" forms a cycle, so its settings do not apply here',
      ]);
    });

    test('an inherited config is not overwritten', async () => {
      const base = config(jsx);
      const { dir, cleanup } = await createFixture({
        ...app,
        'tsconfig.json': config({ paths }, ['./first', 'shared-config']),
        'first.json': '{}',
        'node_modules/shared-config/tsconfig.json': base,
      });
      try {
        const main = join(dir, 'src/main.tsx');
        for (const target of ['first.json', 'node_modules/shared-config/tsconfig.json']) {
          for (const mode of [['--bundle'], []]) {
            const result = await runZntcInDir(dir, [...mode, main, '-o', join(dir, target)], {
              bin,
            });
            expect(result.exitCode, target).not.toBe(0);
          }
        }
        expect(readFileSync(join(dir, 'first.json'), 'utf8')).toBe('{}');
        expect(readFileSync(join(dir, 'node_modules/shared-config/tsconfig.json'), 'utf8')).toBe(
          base,
        );
      } finally {
        await cleanup();
      }
    });
  });
}

test('watch follows every inherited config, also one that is installed later', async () => {
  const { dir, cleanup } = await createFixture({
    'main.tsx': 'console.log(<b />);',
    'tsconfig.json': config({}, ['./first.json', 'shared-config']),
    'first.json': config({ jsxFactory: 'one' }),
  });
  const output = join(dir, 'out.js');
  const log = join(dir, 'watch.ndjson');
  const proc = spawnWatchJson(
    ['--bundle', join(dir, 'main.tsx'), '--watch-json', '-o', output],
    log,
  );
  const tail = createNdjsonTail();
  let builds = 0;
  const next = async () => {
    builds += 1;
    const lines = await waitForNdjsonLines(log, builds, tail);
    expect(lines[builds - 1].success ?? true).toBe(true);
    return readFileSync(output, 'utf8');
  };
  try {
    expect(await next()).toContain('one("b"');
    writeFileSync(join(dir, 'first.json'), config({ jsxFactory: 'two' }));
    expect(await next()).toContain('two("b"');
    mkdirSync(join(dir, 'node_modules/shared-config'), { recursive: true });
    writeFileSync(
      join(dir, 'node_modules/shared-config/tsconfig.json'),
      config({ jsxFactory: 'three' }),
    );
    expect(await next()).toContain('three("b"');
  } finally {
    await killAndWait(proc);
    await cleanup();
  }
}, 25000);
