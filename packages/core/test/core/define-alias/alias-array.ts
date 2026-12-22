import {
  describe,
  test,
  expect,
  build,
  buildSync,
  mkdtempSync,
  writeFileSync,
  mkdirSync,
  rmSync,
  join,
  tmpdir,
} from './helpers';

describe('@zntc/core define/alias > alias array', () => {
  test('alias array: string find — exact 매칭', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-alias-array-string-'));
    writeFileSync(join(dir, 'real.ts'), 'export const x = "ALIAS_ARRAY_STRING_VALUE";');
    writeFileSync(join(dir, 'index.ts'), 'import { x } from "virtual";\nconsole.log(x);');

    const result = await build({
      entryPoints: [join(dir, 'index.ts')],
      alias: [{ find: 'virtual', replacement: join(dir, 'real.ts') }],
    });
    expect(result.errors.length).toBe(0);
    expect(result.outputFiles[0].text).toContain('ALIAS_ARRAY_STRING_VALUE');
    rmSync(dir, { recursive: true, force: true });
  });

  test('alias array: RegExp find — capture group 치환 ($1)', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-alias-array-regex-'));
    writeFileSync(join(dir, 'components.ts'), 'export const Btn = "ALIAS_REGEX_BTN";');
    writeFileSync(join(dir, 'index.ts'), 'import { Btn } from "@/components";\nconsole.log(Btn);');

    const result = await build({
      entryPoints: [join(dir, 'index.ts')],
      // `@/components` → `<dir>/components` (디렉토리는 index 자동 또는 .ts 추가 — 여기선 정확 path 매핑).
      alias: [{ find: /^@\/(.*)$/, replacement: join(dir, '$1.ts') }],
    });
    expect(result.errors.length).toBe(0);
    expect(result.outputFiles[0].text).toContain('ALIAS_REGEX_BTN');
    rmSync(dir, { recursive: true, force: true });
  });

  // Its callbacks can only run on the calling thread. Several modules on each
  // level used to be handed to workers, which could not answer them.
  test('alias array: buildSync resolves every module of a larger graph', () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-alias-array-sync-'));
    const names = Array.from({ length: 8 }, (_, i) => `m${i}`);
    for (const name of names) {
      writeFileSync(join(dir, `${name}.ts`), `import { v } from "@/${name}-dep"; console.log(v);`);
      writeFileSync(join(dir, `${name}-dep.ts`), `export const v = "VALUE_${name}";`);
    }
    writeFileSync(join(dir, 'index.ts'), names.map((name) => `import "@/${name}";`).join('\n'));

    const result = buildSync({
      entryPoints: [join(dir, 'index.ts')],
      alias: [{ find: /^@\/(.*)$/, replacement: join(dir, '$1.ts') }],
    });
    expect(result.errors).toEqual([]);
    for (const name of names) expect(result.outputFiles[0].text).toContain(`VALUE_${name}`);
    rmSync(dir, { recursive: true, force: true });
  });

  test('alias array: 매칭 순서 — 첫번째 매치 적용', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-alias-array-order-'));
    writeFileSync(join(dir, 'first.ts'), 'export const v = "ALIAS_FIRST_MATCH";');
    writeFileSync(join(dir, 'second.ts'), 'export const v = "ALIAS_SECOND_MATCH";');
    writeFileSync(join(dir, 'index.ts'), 'import { v } from "shared";\nconsole.log(v);');

    const result = await build({
      entryPoints: [join(dir, 'index.ts')],
      alias: [
        { find: 'shared', replacement: join(dir, 'first.ts') },
        { find: 'shared', replacement: join(dir, 'second.ts') },
      ],
    });
    expect(result.errors.length).toBe(0);
    expect(result.outputFiles[0].text).toContain('ALIAS_FIRST_MATCH');
    expect(result.outputFiles[0].text).not.toContain('ALIAS_SECOND_MATCH');
    rmSync(dir, { recursive: true, force: true });
  });

  test('alias array: RegExp `g` flag 도 매 import 안전 적용 (lastIndex 부작용 없음)', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-alias-array-gflag-'));
    writeFileSync(join(dir, 'a.ts'), 'export const a = "ALIAS_GFLAG_A";');
    writeFileSync(join(dir, 'b.ts'), 'export const b = "ALIAS_GFLAG_B";');
    writeFileSync(
      join(dir, 'index.ts'),
      'import { a } from "@/a";\nimport { b } from "@/b";\nconsole.log(a, b);',
    );

    // `g` flag — find.test() 패턴이었다면 두 번째 호출에서 lastIndex 부작용으로 false 반환.
    // String.prototype.search 는 g flag 무시하므로 두 import 모두 매칭되어야 함.
    const result = await build({
      entryPoints: [join(dir, 'index.ts')],
      alias: [{ find: /^@\/(.*)$/g, replacement: join(dir, '$1.ts') }],
    });
    expect(result.errors.length).toBe(0);
    expect(result.outputFiles[0].text).toContain('ALIAS_GFLAG_A');
    expect(result.outputFiles[0].text).toContain('ALIAS_GFLAG_B');
    rmSync(dir, { recursive: true, force: true });
  });

  // #4649 — 기존 테스트는 replacement 에 확장자까지 넣어서 확장자 해석이 필요 없었다.
  // 실사용은 디렉토리를 가리키므로(`{'@': path.resolve('src')}`) 치환 뒤 한 번 더 해석해야
  // 한다. 그게 빠져 있어 `No loader is configured` 로 죽었다.
  test('alias array: 디렉토리 target — 치환 후 확장자 해석까지 이어진다', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-alias-array-dir-'));
    mkdirSync(join(dir, 'src', 'lib'), { recursive: true });
    writeFileSync(join(dir, 'src', 'lib', 'value.ts'), 'export const v = "ALIAS_DIR_TARGET";');
    writeFileSync(join(dir, 'index.ts'), 'import { v } from "@/lib/value";\nconsole.log(v);');

    const result = await build({
      entryPoints: [join(dir, 'index.ts')],
      alias: [{ find: '@', replacement: join(dir, 'src') }],
    });
    expect(result.errors.length).toBe(0);
    expect(result.outputFiles[0].text).toContain('ALIAS_DIR_TARGET');
    rmSync(dir, { recursive: true, force: true });
  });

  test('alias array: RegExp + 디렉토리 target', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-alias-array-dir-re-'));
    mkdirSync(join(dir, 'src', 'lib'), { recursive: true });
    writeFileSync(join(dir, 'src', 'lib', 'value.ts'), 'export const v = "ALIAS_DIR_REGEX";');
    writeFileSync(join(dir, 'index.ts'), 'import { v } from "@/lib/value";\nconsole.log(v);');

    const result = await build({
      entryPoints: [join(dir, 'index.ts')],
      alias: [{ find: /^@\//, replacement: `${join(dir, 'src')}/` }],
    });
    expect(result.errors.length).toBe(0);
    expect(result.outputFiles[0].text).toContain('ALIAS_DIR_REGEX');
    rmSync(dir, { recursive: true, force: true });
  });

  test('alias array: 디렉토리 index 도 해석된다', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-alias-array-index-'));
    mkdirSync(join(dir, 'src', 'lib'), { recursive: true });
    writeFileSync(join(dir, 'src', 'lib', 'index.ts'), 'export const v = "ALIAS_DIR_INDEX";');
    writeFileSync(join(dir, 'index.ts'), 'import { v } from "@/lib";\nconsole.log(v);');

    const result = await build({
      entryPoints: [join(dir, 'index.ts')],
      alias: [{ find: '@', replacement: join(dir, 'src') }],
    });
    expect(result.errors.length).toBe(0);
    expect(result.outputFiles[0].text).toContain('ALIAS_DIR_INDEX');
    rmSync(dir, { recursive: true, force: true });
  });

  // #4649 적대 검증에서 나온 축 — buildSync 도 디렉토리 target 을 해석해야 한다.
  // 예전엔 `NapiSyncPlugin` 이 hook 컨텍스트를 안 넘겨 `this.resolve` 가 없었고,
  // 확장자 없는 경로에서 `No loader is configured` 로 죽었다.
  test('alias array: buildSync + 디렉토리 target', () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-alias-array-syncdir-'));
    mkdirSync(join(dir, 'src', 'lib'), { recursive: true });
    writeFileSync(join(dir, 'src', 'lib', 'value.ts'), 'export const v = "ALIAS_SYNC_DIR";');
    writeFileSync(join(dir, 'index.ts'), 'import { v } from "@/lib/value";\nconsole.log(v);');

    const result = buildSync({
      entryPoints: [join(dir, 'index.ts')],
      alias: [{ find: '@', replacement: join(dir, 'src') }],
    });
    expect(result.errors.length).toBe(0);
    expect(result.outputFiles[0].text).toContain('ALIAS_SYNC_DIR');
    rmSync(dir, { recursive: true, force: true });
  });

  test('alias array: 매칭 순서 — 첫 번째 항목이 이긴다', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-alias-array-order-'));
    mkdirSync(join(dir, 'a'), { recursive: true });
    mkdirSync(join(dir, 'b'), { recursive: true });
    writeFileSync(join(dir, 'a', 'v.ts'), 'export const v = "ALIAS_ORDER_FIRST";');
    writeFileSync(join(dir, 'b', 'v.ts'), 'export const v = "ALIAS_ORDER_SECOND";');
    writeFileSync(join(dir, 'index.ts'), 'import { v } from "@/v";\nconsole.log(v);');

    const result = await build({
      entryPoints: [join(dir, 'index.ts')],
      alias: [
        { find: '@', replacement: join(dir, 'a') },
        { find: '@', replacement: join(dir, 'b') },
      ],
    });
    expect(result.errors.length).toBe(0);
    expect(result.outputFiles[0].text).toContain('ALIAS_ORDER_FIRST');
    expect(result.outputFiles[0].text).not.toContain('ALIAS_ORDER_SECOND');
    rmSync(dir, { recursive: true, force: true });
  });

  test('alias array: 매칭 안 되면 통과시킨다 (anti-regression)', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-alias-array-pass-'));
    mkdirSync(join(dir, 'lib'), { recursive: true });
    writeFileSync(join(dir, 'lib', 'v.ts'), 'export const v = "ALIAS_PASSTHROUGH";');
    writeFileSync(join(dir, 'index.ts'), 'import { v } from "./lib/v";\nconsole.log(v);');

    const result = await build({
      entryPoints: [join(dir, 'index.ts')],
      alias: [{ find: '@', replacement: join(dir, 'nowhere') }],
    });
    expect(result.errors.length).toBe(0);
    expect(result.outputFiles[0].text).toContain('ALIAS_PASSTHROUGH');
    rmSync(dir, { recursive: true, force: true });
  });

  test('alias array: buildSync 에서 sync dispatcher로 동작', () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-alias-array-sync-'));
    writeFileSync(join(dir, 'index.ts'), 'import { msg } from "@/aliased";\nconsole.log(msg);');
    writeFileSync(join(dir, 'aliased.ts'), 'export const msg = "ALIAS_ARRAY_SYNC";');

    const result = buildSync({
      entryPoints: [join(dir, 'index.ts')],
      alias: [{ find: /^@\/(.*)$/, replacement: join(dir, '$1.ts') }],
    });

    expect(result.errors.length).toBe(0);
    expect(result.outputFiles[0].text).toContain('ALIAS_ARRAY_SYNC');
    rmSync(dir, { recursive: true, force: true });
  });
});

// plugin 이 onResolve 에서 `{ path, external: true }` 를 반환하는 경로. 타입에 문서화돼
// 있었지만 native 가 `is_external` 을 파싱만 하고 버려서 일반 파일로 취급했고,
// 넘기면 graph 의 "미설계" panic 에 걸렸다. alias → external 조합이 이 경로를 탄다.
describe('@zntc/core define/alias > alias → external', () => {
  test('배열 alias 의 치환 결과가 external 이면 import 가 보존된다', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-alias-ext-'));
    writeFileSync(join(dir, 'index.ts'), 'import "old-name";\nconsole.log(1);');

    const result = await build({
      entryPoints: [join(dir, 'index.ts')],
      format: 'esm',
      alias: [{ find: 'old-name', replacement: 'new-ext-pkg' }],
      external: ['new-ext-pkg'],
    });
    expect(result.errors.length).toBe(0);
    expect(result.outputFiles[0].text).toContain('new-ext-pkg');
    rmSync(dir, { recursive: true, force: true });
  });

  test('plugin 이 external 을 반환하면 지정자를 재작성할 수 있다', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-plugin-ext-'));
    writeFileSync(join(dir, 'index.ts'), 'import "from-name";\nconsole.log(1);');

    const result = await build({
      entryPoints: [join(dir, 'index.ts')],
      format: 'esm',
      plugins: [
        {
          name: 'ext',
          setup(b) {
            b.onResolve({ filter: /.*/ }, (a) =>
              a.path === 'from-name' ? { path: 'to-name', external: true } : null,
            );
          },
        },
      ],
    });
    expect(result.errors.length).toBe(0);
    expect(result.outputFiles[0].text).toContain('to-name');
    expect(result.outputFiles[0].text).not.toContain('from-name');
    rmSync(dir, { recursive: true, force: true });
  });
});
