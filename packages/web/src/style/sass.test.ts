import { afterEach, beforeEach, describe, expect, test } from 'bun:test';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, relative } from 'node:path';

import {
  buildCssPreprocessorProxy,
  compiledCssPath,
  CSS_PREPROCESSOR_EXTENSIONS,
  cssPreprocessorOutputPath,
  isCssModulePreprocessorFile,
  isCssPreprocessorFile,
  sassSourceOf,
} from './sass.ts';

describe('CSS_PREPROCESSOR_EXTENSIONS', () => {
  test('.scss / .sass 만 포함', () => {
    expect(CSS_PREPROCESSOR_EXTENSIONS.has('.scss')).toBe(true);
    expect(CSS_PREPROCESSOR_EXTENSIONS.has('.sass')).toBe(true);
    expect(CSS_PREPROCESSOR_EXTENSIONS.has('.css')).toBe(false);
    expect(CSS_PREPROCESSOR_EXTENSIONS.has('.less')).toBe(false);
  });
});

describe('isCssPreprocessorFile', () => {
  test('.scss / .sass true', () => {
    expect(isCssPreprocessorFile('a.scss')).toBe(true);
    expect(isCssPreprocessorFile('/abs/x.sass')).toBe(true);
  });

  test('그 외 false', () => {
    expect(isCssPreprocessorFile('a.css')).toBe(false);
    expect(isCssPreprocessorFile('a.less')).toBe(false);
    expect(isCssPreprocessorFile('a.ts')).toBe(false);
    expect(isCssPreprocessorFile('')).toBe(false);
  });
});

describe('isCssModulePreprocessorFile', () => {
  test('.module.scss / .module.sass true', () => {
    expect(isCssModulePreprocessorFile('a.module.scss')).toBe(true);
    expect(isCssModulePreprocessorFile('/abs/x.module.sass')).toBe(true);
  });

  test('일반 .scss/.sass false', () => {
    expect(isCssModulePreprocessorFile('a.scss')).toBe(false);
    expect(isCssModulePreprocessorFile('a.sass')).toBe(false);
  });

  test('.module.css 는 false (preprocessor 아님)', () => {
    expect(isCssModulePreprocessorFile('a.module.css')).toBe(false);
  });
});

describe('cssPreprocessorOutputPath', () => {
  test('.scss → .css', () => {
    expect(cssPreprocessorOutputPath('a.scss')).toBe('a.css');
  });

  test('.sass → .css', () => {
    expect(cssPreprocessorOutputPath('/abs/x.sass')).toBe('/abs/x.css');
  });

  test('case-sensitive — `.SCSS` 는 처리 안 함 (isCssPreprocessorFile gate 와 일치)', () => {
    // `isCssPreprocessorFile` 의 extname 기반 lookup 이 case-sensitive 라
    // .SCSS 는 처음부터 인식 안 됨. 두 함수 일관 (#2539).
    expect(cssPreprocessorOutputPath('a.SCSS')).toBe('a.SCSS');
  });

  test('.module.scss → .module.css', () => {
    expect(cssPreprocessorOutputPath('a.module.scss')).toBe('a.module.css');
  });

  test('.css 는 변경 없음', () => {
    expect(cssPreprocessorOutputPath('a.css')).toBe('a.css');
  });
});

describe('compiledCssPath', () => {
  let dir: string;
  beforeEach(() => {
    dir = mkdtempSync(join(tmpdir(), 'zntc-sass-names-'));
  });
  afterEach(() => rmSync(dir, { recursive: true, force: true }));
  const touch = (...names: string[]) => names.forEach((name) => writeFileSync(join(dir, name), ''));
  const nameOf = (name: string) => relative(dir, compiledCssPath(join(dir, name)));

  test('keeps clear of a stylesheet that has the usual name', () => {
    touch('a.scss', 'a.module.scss');
    expect(nameOf('a.scss')).toBe('a.css');
    expect(nameOf('a.module.scss')).toBe('a.module.css');
    touch('a.css', 'a.module.css');
    expect(nameOf('a.scss')).toBe('a.scss.css');
    expect(nameOf('a.module.scss')).toBe('a.scss.module.css');
  });

  test('two Sass files that differ in the syntax only have two names', () => {
    touch('a.scss', 'a.sass');
    expect(nameOf('a.scss')).toBe('a.css');
    expect(nameOf('a.sass')).toBe('a.sass.css');
  });

  test('sassSourceOf finds the way back', () => {
    touch('a.scss', 'a.sass', 'b.scss', 'b.css', 'c.module.scss', 'c.module.css', 'd.module.sass');
    const sources = {
      'a.css': 'a.scss',
      'a.sass.css': 'a.sass',
      'b.css': undefined,
      'b.scss.css': 'b.scss',
      'c.module.css': undefined,
      'c.scss.module.css': 'c.module.scss',
      'd.module.css': 'd.module.sass',
      'e.css': undefined,
    };
    for (const [name, source] of Object.entries(sources)) {
      expect(sassSourceOf(join(dir, name)), name).toBe(source && join(dir, source));
    }
  });
});

describe('buildCssPreprocessorProxy', () => {
  test('basename 만 import 하는 한 줄 proxy', () => {
    expect(buildCssPreprocessorProxy('/abs/path/a.css')).toBe(`import "./a.css";\n`);
  });

  test('이름 안에 special char 도 JSON.stringify 로 escape', () => {
    expect(buildCssPreprocessorProxy('/x/has"quote.css')).toContain(`"./has\\"quote.css"`);
  });
});
