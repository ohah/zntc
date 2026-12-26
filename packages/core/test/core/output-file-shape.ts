// OutputFile 의 contract 검증 — esbuild API 동등:
//   `contents: Uint8Array` (NAPI buffer, byte-level safe)
//   `text: string` (lazy `TextDecoder` getter, reference-aware cache)
//
// 회귀 가드 대상 (배포 안 한 1.0 cleanup 흐름):
//   1. NAPI 가 `napi_create_buffer_copy` 로 contents 노출 (string 아님)
//   2. JS layer 가 `attachTextGetter` 로 lazy text getter 부착
//   3. cached text 가 `file.contents` reassign 시 reference 비교로 자동 invalidate
//      → `postProcessCssOutputs` 의 lightningcss minify 가 in-place 갱신 후에도
//        `file.text` 가 새 byte sequence 를 반영해야 한다.

import {
  describe,
  test,
  expect,
  beforeAll,
  afterAll,
  build,
  buildSync,
  existsSync,
  mkdtempSync,
  readFileSync,
  symlinkSync,
  writeFileSync,
  rmSync,
  join,
  tmpdir,
} from './helpers';

describe('OutputFile shape contract — contents (Uint8Array) + lazy text getter', () => {
  let dir: string;

  beforeAll(() => {
    dir = mkdtempSync(join(tmpdir(), 'zntc-output-shape-'));
    writeFileSync(join(dir, 'entry.ts'), 'export const greet = (n: string) => `hi, ${n}`;\n');
  });

  afterAll(() => {
    rmSync(dir, { recursive: true, force: true });
  });

  test('buildSync: outputFiles[i].contents 는 Uint8Array, text 는 string getter', () => {
    const result = buildSync({ entryPoints: [join(dir, 'entry.ts')] });
    expect(result.outputFiles.length).toBeGreaterThan(0);
    const file = result.outputFiles[0];

    expect(file.contents).toBeInstanceOf(Uint8Array);
    expect(typeof file.text).toBe('string');
    expect(file.text.length).toBeGreaterThan(0);
  });

  test('build: outputFiles[i].contents 는 Uint8Array, text 는 string getter', async () => {
    const result = await build({ entryPoints: [join(dir, 'entry.ts')] });
    expect(result.outputFiles.length).toBeGreaterThan(0);
    const file = result.outputFiles[0];

    expect(file.contents).toBeInstanceOf(Uint8Array);
    expect(typeof file.text).toBe('string');
    expect(file.text.length).toBeGreaterThan(0);
  });

  test('text 는 contents 의 UTF-8 decode 와 byte-equivalent', () => {
    const result = buildSync({ entryPoints: [join(dir, 'entry.ts')] });
    const file = result.outputFiles[0];

    const decoded = new TextDecoder('utf-8').decode(file.contents);
    expect(file.text).toBe(decoded);
  });

  test('text 는 lazy + 같은 contents reference 면 동일 string instance 반환 (cache)', () => {
    const result = buildSync({ entryPoints: [join(dir, 'entry.ts')] });
    const file = result.outputFiles[0];

    const first = file.text;
    const second = file.text;
    // 같은 reference — cached
    expect(second).toBe(first);
  });

  test('contents reassign 후 text 가 새 byte sequence 를 반영 (cache invalidation)', () => {
    const result = buildSync({ entryPoints: [join(dir, 'entry.ts')] });
    const file = result.outputFiles[0];

    const originalText = file.text;
    // postProcessCssOutputs 의 lightningcss minify 시나리오 — file.contents 를 직접 reassign.
    file.contents = new TextEncoder().encode('// replaced contents');
    expect(file.text).toBe('// replaced contents');
    expect(file.text).not.toBe(originalText);
  });

  test('sourcemap 도 contents/text contract 동일', () => {
    const result = buildSync({
      entryPoints: [join(dir, 'entry.ts')],
      sourcemap: true,
    });
    const smFile = result.outputFiles.find((f) => f.path.endsWith('.map'));
    expect(smFile).toBeDefined();
    expect(smFile!.contents).toBeInstanceOf(Uint8Array);
    const map = JSON.parse(smFile!.text);
    expect(map.version).toBe(3);
  });

  for (const compile of [buildSync, build]) {
    test(`${compile.name}: 분할 출력의 소스맵과 청크 메타데이터를 구분한다`, async () => {
      const entry = join(dir, 'split.ts');
      writeFileSync(entry, 'import("./lazy").then(m => console.log(m.name));');
      writeFileSync(join(dir, 'lazy.ts'), 'export const name = "lazy";');
      const result = await compile({
        entryPoints: [entry],
        format: 'esm',
        splitting: true,
        entryNames: 'entries/[name]',
        chunkNames: 'chunks/[name]-[hash]',
        sourcemap: true,
      });
      expect(result.hasBlockingErrors).toBe(false);
      const files = result.outputFiles;
      expect(files).toHaveLength(4);
      for (const i of [0, 2]) {
        const chunk = files[i];
        const map = files[i + 1];
        expect(chunk.moduleIds).toHaveLength(1);
        expect(map.path).toBe(chunk.path + '.map');
        expect(map.moduleIds).toBeUndefined();
        expect(JSON.parse(map.text).file).toBe(chunk.path);
        expect(map.contents).toBeInstanceOf(Uint8Array);
      }
    });
  }

  test('입력 파일을 가리키는 소스맵 링크가 있으면 첫 파일 쓰기 전 중단한다', () => {
    const entry = join(dir, 'protected.ts');
    const outfile = join(dir, 'protected.js');
    const source = 'console.log("source");';
    writeFileSync(entry, source);
    symlinkSync(entry, outfile + '.map');
    expect(() => buildSync({ entryPoints: [entry], outfile, sourcemap: true })).toThrow(
      'would overwrite input file',
    );
    expect(existsSync(outfile)).toBe(false);
    expect(readFileSync(entry, 'utf8')).toBe(source);
  });

  test('logLevel 과 다중 포맷을 거쳐도 오류와 쓰기 정책이 유지된다', async () => {
    const entry = join(dir, 'diagnostics.ts');
    const outfile = join(dir, 'diagnostics.js');
    for (const blocked of [false, true]) {
      const specifier = blocked ? './entry' : 'missing-package-zz';
      writeFileSync(entry, `import { absent } from "${specifier}"; console.log(absent);`);
      const options = { entryPoints: [entry], logLevel: 'silent' as const };
      const result = buildSync({ ...options, outfile });
      expect(result.errors).not.toEqual([]);
      expect(result.hasErrors).toBe(true);
      expect(result.hasBlockingErrors).toBe(blocked);
      expect(existsSync(outfile)).toBe(false);
      const multi = await build({ ...options, output: [{ format: 'esm' }, { format: 'cjs' }] });
      expect(multi.errors).not.toEqual([]);
      expect(multi.hasErrors).toBe(true);
      expect(multi.hasBlockingErrors).toBe(blocked);
    }
  });

  test('write: false 면 outputFiles 만 반환 (디스크 write 없음)', () => {
    const result = buildSync({ entryPoints: [join(dir, 'entry.ts')], write: false });
    expect(result.outputFiles.length).toBeGreaterThan(0);
    expect(result.outputFiles[0].contents).toBeInstanceOf(Uint8Array);
  });

  test('text 는 non-enumerable — JSON.stringify / Object.keys 가 contents 와 중복 직렬화 안 함', () => {
    const result = buildSync({ entryPoints: [join(dir, 'entry.ts')] });
    const file = result.outputFiles[0];

    // text getter 가 enumerable 이면 JSON.stringify 가 string body 를 한 번 더 직렬화해 페이로드 2배.
    expect(Object.keys(file)).not.toContain('text');
    expect(JSON.stringify(file)).not.toContain('text');
    // 단 getter 는 여전히 동작.
    expect(typeof file.text).toBe('string');
  });
});
