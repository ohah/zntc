import { writeFileSync } from 'node:fs';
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

export function cssPreprocessorProxyPath(file: string): string {
  return `${cssPreprocessorOutputPath(file)}.js`;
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

export interface TransformCssPreprocessorOptions {
  /** dirty Set — 그 안에 들어있는 파일만 재컴파일. null 이면 전체. */
  dirtyOnly?: ReadonlySet<string> | null;
  /** 컴파일한 파일별 전이 @import/@use 의존(loadedUrls)을 보고하는 콜백. dev watch 가
   *  reverse-dep 맵을 구축해 partial 변경 시 root scss 를 재컴파일하는 데 쓴다 (#71). */
  onDeps?: (file: string, loadedUrls: readonly URL[]) => void;
}

/**
 * `files` (Sass/SCSS 입력) 를 컴파일해 같은 path 의 `.css` + `.css.js` proxy 생성.
 * `import "x.scss"` 와 HTML 의 링크는 번들러가 옆에 있는 결과로 해석한다.
 *
 * dirtyOnly 가 주어지면 그 안에 든 파일만 재컴파일하지만 반환 path 는 전체 (outdir
 * mirror 가 stale 안 되도록).
 */
export function transformCssPreprocessors(
  root: string,
  files: readonly string[],
  logLevel: string | undefined,
  fallbackRequire: NodeRequire,
  options: TransformCssPreprocessorOptions = {},
): string[] {
  if (files.length === 0) return [];
  const { dirtyOnly = null, onDeps = null } = options;
  const targets = dirtyOnly ? files.filter((f) => dirtyOnly.has(f)) : files;
  if (targets.length === 0) return files.map(cssPreprocessorOutputPath);

  const sass = loadSassCompiler(root, fallbackRequire);
  for (const file of targets) {
    const result = compileSassFile(sass, file, root);
    const cssPath = cssPreprocessorOutputPath(file);
    writeFileSync(cssPath, result.css);
    writeFileSync(cssPreprocessorProxyPath(file), buildCssPreprocessorProxy(cssPath));
    if (onDeps && result.loadedUrls) onDeps(file, result.loadedUrls);
  }

  if (logLevel !== 'silent') {
    console.error(`[sass] processed ${targets.length} Sass/SCSS file(s)`);
  }
  return files.map(cssPreprocessorOutputPath);
}
