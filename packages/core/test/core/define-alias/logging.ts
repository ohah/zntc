import {
  describe,
  test,
  expect,
  build,
  buildAppSync,
  buildSync,
  mkdtempSync,
  writeFileSync,
  rmSync,
  join,
  tmpdir,
} from './helpers';

describe('@zntc/core define/alias > logging', () => {
  // They are about what the command line prints. A result never hides an error.
  test('logLevel and logLimit do not change the result', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-loglevel-'));
    const entry = join(dir, 'index.ts');
    const unresolved = ['aaa', 'bbb', 'ccc'].map((name) => `unresolved-pkg-${name}`);
    const lines = unresolved.map((name, i) => `import * as v${i} from "${name}";`);
    writeFileSync(entry, [...lines, 'console.log(v0, v1, v2);'].join('\n'));
    writeFileSync(join(dir, 'index.html'), '<script type="module" src="./index.ts"></script>');
    try {
      const baseline = await build({ entryPoints: [entry] });
      expect(baseline.errors.map(({ specifier }) => specifier).sort()).toEqual(unresolved);
      for (const options of [
        { logLevel: 'silent' },
        { logLevel: 'error' },
        { logLevel: 'warning' },
        { logLimit: 1 },
        { logLevel: 'silent', logLimit: 1 },
      ] as const) {
        for (const result of [
          await build({ entryPoints: [entry], ...options }),
          buildSync({ entryPoints: [entry], ...options }),
          (await build({ entryPoints: [entry], ...options, output: [{ format: 'esm' }] }))!,
        ]) {
          expect(result.errors).toEqual(baseline.errors);
          expect(result.warnings).toEqual(baseline.warnings);
        }
        expect(() => buildAppSync({ root: dir, outdir: 'dist', ...options })).toThrow(
          new RegExp(unresolved.join('[^]*')),
        );
      }
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
