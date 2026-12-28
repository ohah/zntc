import { describe, expect, test } from 'bun:test';
import { readdirSync, readFileSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { findFreePort } from '@zntc/test-helpers';
import { PROBES, REFUSED } from '../../../packages/core/test/cli/app-builder/options/probes';
import { type By, run } from '../../../packages/core/test/cli/app-builder/options/run';
import { createFixture, runZntcInDir, ZNTC_BIN } from './helpers';

test('concurrent option probes get distinct server ports', async () => {
  const ports = await Promise.all(Array.from({ length: 6 }, () => findFreePort()));
  expect(new Set(ports).size).toBe(ports.length);
});

// The native command line knows fewer options than the npm package. Whatever it does not know has to
// be named: an option without an effect and without a word is found by nobody.
describe('options of a page on the native command line', () => {
  for (const command of ['build', 'dev'] as const) {
    for (const [name, probe] of Object.entries(PROBES)) {
      if (command === 'dev' && probe.notInDev) continue;
      test.concurrent(`zntc ${command}: ${name} works, or is named`, async () => {
        const ways: By[] = ['nothing'];
        if (probe.flag) ways.push('flag');
        if ('config' in probe) ways.push('config');
        const outcomes = await Promise.all(
          ways.map((by) => run(command, name, probe, by, ZNTC_BIN)),
        );
        const answers = outcomes.map((outcome, i) => {
          if (probe.shows(outcome)) return 'works';
          const { stderr } = outcome;
          const flag = probe.flag?.[0]?.replace(/[=:].*/, '') ?? '';
          const named = {
            nothing: false,
            flag: stderr.includes(`unknown option: ${flag}`),
            config: Object.keys({ ...probe.with, [name]: 0 }).some((key) =>
              stderr.includes(`'${key}' is not read by the native command line`),
            ),
          };
          return named[ways[i]!] ? 'named' : 'nothing';
        });
        expect(answers[0], outcomes[0]!.stderr).toBe('nothing');
        expect(answers.slice(1), outcomes.map(({ stderr }) => stderr).join('---\n')).not.toContain(
          'nothing',
        );
      }, 180_000);
    }

    for (const [name, { flag, config }] of Object.entries(REFUSED)) {
      test.concurrent(`zntc ${command}: the page decides ${name}`, async () => {
        const probe = { flag, config, shows: () => true };
        if (flag) {
          const { stderr, names } = await run(command, name, probe, 'flag', ZNTC_BIN);
          expect(stderr).toMatch(/cannot be set for an HTML page: |unknown option: /);
          expect(names).toEqual([]);
        }
        const { stderr, js } = await run(command, name, probe, 'config', ZNTC_BIN);
        const message = `warning: '${name}' of the config has no effect on an HTML page: `;
        expect(stderr.split(message), stderr).toHaveLength(2);
        expect(js).toContain('MAIN');
      }, 180_000);
    }
  }
});

test('the config names what goes in and out', async () => {
  const entries = ['src/a.js'];
  const cases: [config: object, args: string[], files: string[], text: string][] = [
    [{ entryPoints: entries, outfile: 'dist/x.js' }, [], ['x.js'], 'from "./b.js"'],
    [{ outfile: 'dist/x.js' }, ['src/a.js'], ['x.js'], 'from "./b.js"'],
    [{ outdir: 'dist' }, ['src/a.js'], ['a.js'], 'from "./b.js"'],
    [{ entryPoints: entries, outfile: 'dist/x.js' }, ['--bundle'], ['x.js'], '"B"'],
    [{ entryPoints: entries, outdir: 'dist' }, ['--bundle'], ['bundle.js'], '"B"'],
    [{ entryPoints: ['src/none.js'], outdir: 'dist' }, ['src/a.js'], ['a.js'], 'from "./b.js"'],
    [{ outdir: 'other' }, ['src/a.js', '--outdir', 'dist'], ['a.js'], 'from "./b.js"'],
  ];
  for (const [config, args, files, text] of cases) {
    const { dir, cleanup } = await createFixture({
      'src/a.js': "import { b } from './b.js'; console.log(b);",
      'src/b.js': "export const b = 'B';",
      'zntc.config.json': JSON.stringify(config),
    });
    try {
      const result = await runZntcInDir(dir, args);
      const what = `${JSON.stringify(config)} zntc ${args.join(' ')}: ${result.stderr}`;
      expect(result.exitCode, what).toBe(0);
      expect(result.stderr, what).not.toContain('not read');
      expect(readdirSync(join(dir, 'dist')), what).toEqual(files);
      expect(readFileSync(join(dir, 'dist', files[0]!), 'utf8'), what).toContain(text);
    } finally {
      await cleanup();
    }
  }
});

test('the page of the current folder needs no argument', async () => {
  const { dir, cleanup } = await createFixture({
    'index.html': '<script type="module" src="/main.js"></script>',
    'main.js': "console.log('MAIN');",
  });
  try {
    for (const bin of ['zig', 'js'] as const) {
      const built = await runZntcInDir(dir, ['build'], { bin });
      expect(built.exitCode, built.stderr).toBe(0);
      expect(readdirSync(join(dir, 'dist')), built.stdout).toContain('index.html');
      rmSync(join(dir, 'dist'), { recursive: true });
    }
    const alone = await runZntcInDir(dir, []);
    expect(alone.stdout).toContain('Usage:');
  } finally {
    await cleanup();
  }
});

test('one output cannot take several files', async () => {
  const { dir, cleanup } = await createFixture({ 'a.js': 'a();', 'b.js': 'b();' });
  try {
    const result = await runZntcInDir(dir, ['a.js', 'b.js', '--outdir', 'dist']);
    expect(result.exitCode).toBe(1);
    expect(result.stderr).toContain('several files need --bundle');
  } finally {
    await cleanup();
  }
});
