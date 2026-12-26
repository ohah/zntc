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

describe('import.meta.glob > basic patterns', () => {
  let dir: string;

  beforeAll(() => {
    dir = mkdtempSync(join(tmpdir(), 'zntc-glob-'));
    mkdirSync(join(dir, 'pages'), { recursive: true });
    writeFileSync(join(dir, 'pages', 'Home.tsx'), 'export default "Home";');
    writeFileSync(join(dir, 'pages', 'About.tsx'), 'export default "About";');
    writeFileSync(join(dir, 'pages', 'Contact.tsx'), 'export default "Contact";');
  });

  afterAll(() => {
    rmSync(dir, { recursive: true, force: true });
  });

  /** 번들의 `m` 을 읽는다. 원본 파일을 다시 찾지 않도록 다른 폴더에서 실행한다. */
  async function load(name: string, text: string) {
    const out = join(mkdtempSync(join(dir, 'out-')), `${name}.mjs`);
    writeFileSync(out, text);
    return (await import(out)).m;
  }

  test('기본 glob: lazy import 객체 생성', async () => {
    writeFileSync(
      join(dir, 'entry.ts'),
      'const m = import.meta.glob("./pages/*.tsx");\nexport { m };',
    );
    const result = buildSync({ entryPoints: [join(dir, 'entry.ts')], format: 'esm' });
    expect(result.errors.length).toBe(0);
    const text = result.outputFiles[0].text;
    const m = await load('entry', text);
    expect(Object.keys(m)).toEqual([
      './pages/About.tsx',
      './pages/Contact.tsx',
      './pages/Home.tsx',
    ]);
    expect((await m['./pages/Home.tsx']()).default).toBe('Home');
  });

  test('#4372 minify 시 glob 객체에 newline/공백 없음 (minify invariant)', () => {
    writeFileSync(
      join(dir, 'min.ts'),
      'const m = import.meta.glob("./pages/*.tsx");\nexport { m };',
    );
    const result = buildSync({ entryPoints: [join(dir, 'min.ts')], format: 'esm', minify: true });
    expect(result.errors.length).toBe(0);
    const text = result.outputFiles[0].text;
    // 과거 glob 객체는 하드코딩 "\n"/"  " 와 `() => ` 공백을 minify 출력에도 흘렸다.
    expect(text).toContain('"./pages/Home.tsx":()=>');
    expect(text).not.toContain('"./pages/Home.tsx": (');
  });

  test('매칭 파일 없는 패턴 → 빈 객체', async () => {
    writeFileSync(
      join(dir, 'empty.ts'),
      'const m = import.meta.glob("./nonexistent/*.ts");\nexport { m };',
    );
    const result = buildSync({ entryPoints: [join(dir, 'empty.ts')], format: 'esm' });
    expect(result.errors.length).toBe(0);
    expect(await load('empty', result.outputFiles[0].text)).toEqual({});
  });

  test('다른 확장자 패턴', async () => {
    writeFileSync(join(dir, 'pages', 'data.json'), '{"key":"value"}');
    writeFileSync(
      join(dir, 'json-glob.ts'),
      'const m = import.meta.glob("./pages/*.json");\nexport { m };',
    );
    const result = buildSync({ entryPoints: [join(dir, 'json-glob.ts')], format: 'esm' });
    expect(result.errors.length).toBe(0);
    const m = await load('json', result.outputFiles[0].text);
    expect((await m['./pages/data.json']()).default).toEqual({ key: 'value' });
  });
});
