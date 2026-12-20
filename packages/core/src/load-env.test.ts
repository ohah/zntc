import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import { envToDefine, loadEnv, loadEnvForCli } from '../index.ts';

describe('loadEnv', () => {
  let dir: string;

  beforeAll(() => {
    dir = mkdtempSync(join(tmpdir(), 'zntc-load-env-'));
  });

  afterAll(() => rmSync(dir, { recursive: true, force: true }));

  function reset() {
    rmSync(dir, { recursive: true, force: true });
    mkdirSync(dir);
  }

  test('.env 파일이 없으면 빈 객체', () => {
    reset();
    expect(loadEnv('production', dir)).toEqual({});
  });

  test('envDir 가 파일을 가리키면 throw 대신 빈 객체 (ENOTDIR swallow)', () => {
    // RN dev (#2605) 에서 positional arg 가 entry 파일이라 envDir 가 잘못
    // 파일 경로가 되는 케이스 회귀 방지. readFileIfExists 의 ENOTDIR 처리.
    reset();
    const filePath = join(dir, 'index.js');
    writeFileSync(filePath, '// entry');
    expect(() => loadEnv('production', filePath)).not.toThrow();
    expect(loadEnv('production', filePath)).toEqual({});
  });

  test('.env 단일 파일: prefix 일치 키만 노출', () => {
    reset();
    writeFileSync(
      join(dir, '.env'),
      'VITE_API=https://api.example.com\nSECRET_KEY=hidden\nZNTC_FLAG=on',
    );
    const env = loadEnv('production', dir);
    expect(env).toEqual({
      VITE_API: 'https://api.example.com',
      ZNTC_FLAG: 'on',
    });
    expect(env.SECRET_KEY).toBeUndefined();
  });

  test('4단계 우선순위: .env < .env.local < .env.{mode} < .env.{mode}.local', () => {
    reset();
    writeFileSync(join(dir, '.env'), 'VITE_KEY=base');
    writeFileSync(join(dir, '.env.local'), 'VITE_KEY=local');
    writeFileSync(join(dir, '.env.production'), 'VITE_KEY=prod');
    writeFileSync(join(dir, '.env.production.local'), 'VITE_KEY=prod-local');
    expect(loadEnv('production', dir).VITE_KEY).toBe('prod-local');

    rmSync(join(dir, '.env.production.local'));
    expect(loadEnv('production', dir).VITE_KEY).toBe('prod');

    rmSync(join(dir, '.env.production'));
    expect(loadEnv('production', dir).VITE_KEY).toBe('local');

    rmSync(join(dir, '.env.local'));
    expect(loadEnv('production', dir).VITE_KEY).toBe('base');
  });

  test('mode 별 분기: development 모드는 .env.development 사용', () => {
    reset();
    writeFileSync(join(dir, '.env'), 'VITE_HOST=base');
    writeFileSync(join(dir, '.env.development'), 'VITE_HOST=dev');
    writeFileSync(join(dir, '.env.production'), 'VITE_HOST=prod');
    expect(loadEnv('development', dir).VITE_HOST).toBe('dev');
    expect(loadEnv('production', dir).VITE_HOST).toBe('prod');
    expect(loadEnv('staging', dir).VITE_HOST).toBe('base');
  });

  test('커스텀 prefix: 단일 string + 배열 둘 다 지원', () => {
    reset();
    writeFileSync(join(dir, '.env'), 'VITE_A=1\nMY_B=2\nNEXT_PUBLIC_C=3');
    expect(loadEnv('production', dir, 'MY_')).toEqual({ MY_B: '2' });
    expect(loadEnv('production', dir, ['MY_', 'NEXT_PUBLIC_'])).toEqual({
      MY_B: '2',
      NEXT_PUBLIC_C: '3',
    });
  });

  test('주석 / 빈 라인 / invalid 키 무시', () => {
    reset();
    writeFileSync(
      join(dir, '.env'),
      [
        '# top comment',
        '',
        'VITE_OK=1',
        '# inline comment is whole-line only',
        '  VITE_TRIM = 2  ',
        '1INVALID=skipped',
        '=onlyEqual',
      ].join('\n'),
    );
    expect(loadEnv('production', dir)).toEqual({
      VITE_OK: '1',
      VITE_TRIM: '2',
    });
  });

  test('unquoted value 뒤의 인라인 주석 제거 (dotenv 16+ 호환)', () => {
    reset();
    writeFileSync(
      join(dir, '.env'),
      [
        'VITE_PLAIN=val # 인라인 주석',
        'VITE_QUOTED="val # not comment"',
        'VITE_NO_SPACE=foo#noStrip',
      ].join('\n'),
    );
    const env = loadEnv('production', dir);
    expect(env.VITE_PLAIN).toBe('val');
    // quoted 값 안의 # 는 보존.
    expect(env.VITE_QUOTED).toBe('val # not comment');
    // # 앞에 공백 없으면 strip 안 됨 (보수적 — 사용자 의도 가능).
    expect(env.VITE_NO_SPACE).toBe('foo#noStrip');
  });

  test('따옴표로 감싼 값은 따옴표 제거', () => {
    reset();
    writeFileSync(
      join(dir, '.env'),
      `VITE_DOUBLE="hello world"\nVITE_SINGLE='single quoted'\nVITE_PLAIN=plain`,
    );
    expect(loadEnv('production', dir)).toEqual({
      VITE_DOUBLE: 'hello world',
      VITE_SINGLE: 'single quoted',
      VITE_PLAIN: 'plain',
    });
  });

  test('value 안의 = 보존', () => {
    reset();
    writeFileSync(join(dir, '.env'), 'VITE_URL=https://example.com?q=1&r=2');
    expect(loadEnv('production', dir).VITE_URL).toBe('https://example.com?q=1&r=2');
  });
});

describe('envToDefine', () => {
  test('MODE/PROD/DEV/SSR 자동 주입 + 사용자 키 포함', () => {
    const define = envToDefine({ VITE_API: 'https://api' }, 'production');
    expect(define).toEqual({
      'import.meta.env': JSON.stringify({
        MODE: 'production',
        PROD: true,
        DEV: false,
        SSR: false,
        BASE_URL: '/',
        VITE_API: 'https://api',
      }),
      'import.meta.env.MODE': '"production"',
      'import.meta.env.PROD': 'true',
      'import.meta.env.DEV': 'false',
      'import.meta.env.SSR': 'false',
      'import.meta.env.BASE_URL': '"/"',
      'import.meta.env.VITE_API': '"https://api"',
    });
  });

  test('BASE_URL can be provided and full import.meta.env object is injected', () => {
    const define = envToDefine({ ZNTC_FLAG: 'on' }, 'development', '/app/');
    expect(define['import.meta.env.BASE_URL']).toBe('"/app/"');
    expect(JSON.parse(define['import.meta.env'])).toEqual({
      MODE: 'development',
      PROD: false,
      DEV: true,
      SSR: false,
      BASE_URL: '/app/',
      ZNTC_FLAG: 'on',
    });
  });

  test('development mode: PROD=false, DEV=true', () => {
    const define = envToDefine({}, 'development');
    expect(define['import.meta.env.PROD']).toBe('false');
    expect(define['import.meta.env.DEV']).toBe('true');
  });

  test('값에 따옴표/특수문자 있어도 JSON.stringify 로 안전하게 직렬화', () => {
    const define = envToDefine({ VITE_QUOTE: 'has "quotes" and \\backslash' }, 'production');
    expect(define['import.meta.env.VITE_QUOTE']).toBe('"has \\"quotes\\" and \\\\backslash"');
  });
});

describe('Zig environment adapter', () => {
  test('file-only and CLI reads share one scan, keep empty values and exclude shell-only keys', () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-views-'));
    const oldKey = process.env.CLI_ENV_TEST;
    const oldOnly = process.env.CLI_ENV_ONLY;
    try {
      process.env.CLI_ENV_TEST = '';
      process.env.CLI_ENV_ONLY = 'never-publish';
      writeFileSync(join(dir, '.env'), '\uFEFFCLI_ENV_TEST=first\r\nZNTC_TITLE=title\r\nOTHER=a');
      writeFileSync(
        join(dir, '.env.dev.local'),
        'CLI_ENV_TEST=second\t# trailing\nCLI_ENV_LAST="한 글"',
      );
      expect(loadEnv('dev', dir, 'CLI_ENV_')).toEqual({
        CLI_ENV_TEST: 'second',
        CLI_ENV_LAST: '한 글',
      });
      const html = {};
      const seen: string[] = [];
      const values = loadEnvForCli('dev', dir, 'CLI_ENV_', (path) => seen.push(path), html);
      expect(values).toEqual({ CLI_ENV_TEST: '', CLI_ENV_LAST: '한 글' });
      expect(html).toEqual({ ZNTC_TITLE: 'title' });
      expect(seen).toEqual(
        ['.env', '.env.local', '.env.dev', '.env.dev.local'].map((f) => join(dir, f)),
      );
      expect(loadEnv('dev', dir, [])).toEqual({});
      expect(loadEnv('dev', dir, '').OTHER).toBe('a');
    } finally {
      if (oldKey === undefined) delete process.env.CLI_ENV_TEST;
      else process.env.CLI_ENV_TEST = oldKey;
      if (oldOnly === undefined) delete process.env.CLI_ENV_ONLY;
      else process.env.CLI_ENV_ONLY = oldOnly;
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test('onInput runs before reads, propagates exceptions and survives reentry', () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-inputs-'));
    try {
      const sentinel = new Error('input registration failed');
      expect(() =>
        loadEnv('dev', dir, undefined, () => {
          throw sentinel;
        }),
      ).toThrow(sentinel);
      const result = loadEnv('dev', dir, undefined, (path) => {
        if (path === join(dir, '.env.local')) {
          expect(loadEnv('dev', dir)).toEqual({});
          writeFileSync(path, 'ZNTC_FRESH=created');
        }
      });
      expect(result.ZNTC_FRESH).toBe('created');
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test('nested reads preserve large values across the native buffer fallback', () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-large-env-'));
    const large = '한글-'.repeat(2048);
    try {
      writeFileSync(join(dir, '.env'), 'VITE_BIG=' + large + '\nVITE_LAST=outer');
      writeFileSync(join(dir, '.env.inner'), 'VITE_LAST=inner');
      const outer = loadEnv('outer', dir, undefined, (path) => {
        if (path !== join(dir, '.env.local')) return;
        const inner = loadEnv('inner', dir);
        expect(inner).toEqual({ VITE_BIG: large, VITE_LAST: 'inner' });
        expect(JSON.parse(envToDefine(inner, 'inner')['import.meta.env']).VITE_BIG).toBe(large);
      });
      expect(outer).toEqual({ VITE_BIG: large, VITE_LAST: 'outer' });
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test('full object and individual defines agree on overrides, insertion order and control characters', () => {
    const values = {
      VITE_Z: 'a\0b\b\n\r\t\f\u001f',
      VITE_A: '',
      MODE: 'custom',
      PROD: 'no',
      DEV: 'yes',
    };
    const defines = envToDefine(values, 'production', '/sub/');
    expect(defines['import.meta.env']).toBe(
      JSON.stringify({
        MODE: 'custom',
        PROD: 'no',
        DEV: 'yes',
        SSR: false,
        BASE_URL: '/sub/',
        VITE_Z: values.VITE_Z,
        VITE_A: '',
      }),
    );
    for (const [key, value] of Object.entries(values)) {
      expect(defines['import.meta.env.' + key]).toBe(JSON.stringify(value));
    }
  });
});
