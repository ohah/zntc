import {
  describe,
  test,
  expect,
  beforeAll,
  afterAll,
  buildSync,
  mkdtempSync,
  mkdirSync,
  writeFileSync,
  rmSync,
  join,
  tmpdir,
} from '../helpers';

describe('import.meta.glob > output formats', () => {
  let dir: string;

  beforeAll(() => {
    dir = mkdtempSync(join(tmpdir(), 'zntc-glob-'));
    mkdirSync(join(dir, 'pages'), { recursive: true });
    writeFileSync(join(dir, 'pages', 'Home.tsx'), 'export default "Home";');
  });

  afterAll(() => {
    rmSync(dir, { recursive: true, force: true });
  });

  test('glob + IIFE 포맷 → 객체 리터럴 출력', async () => {
    writeFileSync(
      join(dir, 'iife-glob.ts'),
      'const m = import.meta.glob("./pages/*.tsx");\nexport { m };',
    );
    const result = buildSync({
      entryPoints: [join(dir, 'iife-glob.ts')],
      format: 'iife',
      globalName: 'G',
    });
    expect(result.errors.length).toBe(0);
    const text = result.outputFiles[0].text;
    const { m } = new Function(`${text}; return G;`)();
    expect((await m['./pages/Home.tsx']()).default).toBe('Home');
  });

  test('glob + minify → 축소 후에도 정상 출력', async () => {
    writeFileSync(
      join(dir, 'min-glob.ts'),
      'const m = import.meta.glob("./pages/*.tsx");\nexport { m };',
    );
    const result = buildSync({
      entryPoints: [join(dir, 'min-glob.ts')],
      format: 'esm',
      minify: true,
    });
    expect(result.errors.length).toBe(0);
    const text = result.outputFiles[0].text;
    const out = join(mkdtempSync(join(dir, 'out-')), 'min.mjs');
    writeFileSync(out, text);
    const { m } = await import(out);
    expect((await m['./pages/Home.tsx']()).default).toBe('Home');
  });
});
