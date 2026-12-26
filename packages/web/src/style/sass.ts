import { existsSync } from 'node:fs';
import { basename, dirname, extname } from 'node:path';

import { type NodeRequire, requireFromAppRoot } from './loader.ts';

interface SassCompiler {
  compile: (file: string, options: SassCompileOptions) => SassCompileResult;
}

interface SassCompileOptions {
  style?: 'expanded' | 'compressed';
  loadPaths?: string[];
  sourceMap?: boolean;
}

interface SassCompileResult {
  css: string;
  /** dart-sass 가 컴파일에 사용한 전이 @import/@use URL 목록(자기 자신 포함). dev watch 의
   *  reverse-dep 추적용 — partial(`_x.scss`) 변경 시 이를 import 한 root scss 를 재컴파일 (#71). */
  loadedUrls?: URL[];
}

export const CSS_PREPROCESSOR_EXTENSIONS: ReadonlySet<string> = new Set(['.scss', '.sass']);
const MODULE_PREPROCESSOR_RE = /\.module\.(?:scss|sass)$/;

export function isCssPreprocessorFile(path: string): boolean {
  return CSS_PREPROCESSOR_EXTENSIONS.has(extname(path));
}

export function isCssModulePreprocessorFile(path: string): boolean {
  return MODULE_PREPROCESSOR_RE.test(path);
}

export function cssPreprocessorOutputPath(file: string): string {
  return file.replace(/\.(?:scss|sass)$/, '.css');
}

/**
 * The name of the CSS of `file`. A stylesheet of that name that is there already is another one,
 * and keeps it. The bundler looks for both names.
 */
export function compiledCssPath(file: string): string {
  const usual = cssPreprocessorOutputPath(file);
  const taken =
    existsSync(usual) || (file.endsWith('.sass') && existsSync(`${file.slice(0, -5)}.scss`));
  return taken ? file.replace(/((?:\.module)?)\.(scss|sass)$/, '.$2$1.css') : usual;
}

/** The Sass files that can turn into `cssPath`, whether they exist or not. */
export function sassNamesOf(cssPath: string): string[] {
  const whole = cssPath.slice(0, -'.css'.length);
  const own = whole.replace(/(\.s[ac]ss)(\.module)$/, '$2$1');
  return [`${whole}.scss`, `${whole}.sass`, ...(isCssPreprocessorFile(own) ? [own] : [])];
}

/** The Sass file that turns into `cssPath`, if there is one. */
export function sassSourceOf(cssPath: string): string | undefined {
  return sassNamesOf(cssPath).find((path) => existsSync(path) && compiledCssPath(path) === cssPath);
}

/** Sass compiler 를 app-first / fallback-second 로 require. 모듈 미설치 시 친화 메시지 throw. */
export function loadSassCompiler(root: string, fallbackRequire: NodeRequire): SassCompiler {
  try {
    return requireFromAppRoot(root, fallbackRequire, 'sass') as SassCompiler;
  } catch (err) {
    const code = (err as NodeJS.ErrnoException)?.code;
    throw new Error(
      code === 'MODULE_NOT_FOUND' || code === 'ERR_MODULE_NOT_FOUND'
        ? 'Sass/SCSS support requires the optional `sass` package. Install it with `bun add -d sass` or `npm install -D sass`.'
        : `Failed to load sass: ${(err as { message?: string })?.message ?? err}`,
    );
  }
}

/**
 * Sass 옵션 single source — full transform / dev fast-path / 어느 caller 가 부르
 * 든 같은 옵션 사용 보장. drift 회피용 helper.
 */
export function compileSassFile(
  sass: SassCompiler,
  file: string,
  loadRoot: string,
): SassCompileResult {
  return sass.compile(file, {
    style: 'expanded',
    loadPaths: [dirname(file), loadRoot],
    sourceMap: false,
  });
}

/**
 * `cssPath` 의 basename 만 import 하는 한 줄 ESM proxy. bundler 가 module graph
 * 에서 CSS 를 side-effect 로 추적하기 위한 entry — 실제 CSS 는 build 시 chunk
 * 로 emit, dev 시 컴파일된 CSS 를 outdir 로 mirror 후 HTML `<link>` 로 서빙.
 */
export function buildCssPreprocessorProxy(cssPath: string): string {
  const cssImport = `./${basename(cssPath)}`;
  return `import ${JSON.stringify(cssImport)};\n`;
}
