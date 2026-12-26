import { existsSync, readFileSync, realpathSync } from 'node:fs';
import { dirname, join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  buildCssModuleProxy,
  cssModuleGeneratedCssPath,
  cssModuleProxyPath,
  isCssModuleFile,
  scopeCssModule,
} from './css-modules.ts';
import { isInside, type StylesheetInputs } from './dependencies.ts';
import { type NodeRequire } from './loader.ts';
import {
  collectPostcssMessages,
  type LoadedPostcss,
  logPostcssProcessed,
  type PostcssResult,
} from './postcss.ts';
import {
  buildCssPreprocessorProxy,
  compiledCssPath,
  compileSassFile,
  isCssPreprocessorFile,
  loadSassCompiler,
  sassSourceOf,
} from './sass.ts';

export interface StylePipelineContext {
  /** The application, whose settings and packages apply also to stylesheets around it. */
  root: string;
  postcss: LoadedPostcss | null;
  logLevel: string | undefined;
  fallbackRequire: NodeRequire;
}

/** What a stylesheet turns into. */
export interface PreparedStylesheet {
  source: string;
  /** Its CSS before class names are made unique, by its name beside the source. */
  name: string;
  /** Contents by names beside the source. The bundler finds them there. */
  files: Map<string, string>;
  /** The files Sass read, itself included. */
  sassInputs: string[];
  /** What the plugins of PostCSS read. */
  inputs: StylesheetInputs;
}

/**
 * Sass, then PostCSS, then CSS Modules. The order matters: PostCSS must see compiled CSS, and the
 * selectors that its plugins add get unique names like any other.
 *
 * Every stylesheet is read from its source, and nothing is written.
 */
export async function prepareStylesheets(
  sources: readonly string[],
  context: StylePipelineContext,
): Promise<PreparedStylesheet[]> {
  const { root, logLevel, postcss } = context;
  const realRoot = realpathSync(root);
  // Tools read the neighbours of a file, so they get its real path.
  const real = (path: string): string =>
    isInside(root, path) ? join(realRoot, relative(root, path)) : path;
  const styles = sources.map((source): PreparedStylesheet => {
    const name = isCssPreprocessorFile(source) ? compiledCssPath(source) : source;
    const inputs = { files: new Set<string>(), dirs: new Set<string>() };
    return { source, name, files: new Map(), sassInputs: [], inputs };
  });

  const sassFiles = styles.filter(({ source }) => isCssPreprocessorFile(source));
  if (sassFiles.length > 0) {
    const compiler = loadSassCompiler(root, context.fallbackRequire);
    for (const { source, name, files, sassInputs } of sassFiles) {
      const compiled = compileSassFile(compiler, real(source), realRoot);
      files.set(name, compiled.css);
      if (!isCssModuleFile(name)) files.set(`${name}.js`, buildCssPreprocessorProxy(name));
      for (const url of compiled.loadedUrls ?? []) {
        if (url.protocol === 'file:') sassInputs.push(fileURLToPath(url));
      }
    }
    if (logLevel !== 'silent') {
      console.error(`[sass] processed ${sassFiles.length} Sass/SCSS file(s)`);
    }
  }

  const cssOf = ({ name, files }: PreparedStylesheet): string =>
    files.get(name) ?? readFileSync(name, 'utf8');

  if (postcss) {
    await Promise.all(
      styles.map(async (style) => {
        const { css, map } = await runPostcss(
          postcss,
          real(style.name),
          cssOf(style),
          style.inputs,
        );
        style.files.set(style.name, css);
        if (map) style.files.set(`${style.name}.map`, map.toString());
      }),
    );
    logPostcssProcessed(logLevel, styles.length, postcss.configFile);
  }

  const modules = styles.filter(({ name }) => isCssModuleFile(name));
  for (const style of modules) {
    // The names depend on the way from the application to the file, not on how it was opened.
    const { css, mapping } = scopeCssModule(realRoot, real(style.name), cssOf(style));
    const generated = cssModuleGeneratedCssPath(style.name);
    style.files.set(generated, css);
    style.files.set(cssModuleProxyPath(style.name), buildCssModuleProxy(generated, mapping));
  }
  if (modules.length > 0 && logLevel !== 'silent') {
    console.error(`[css-modules] processed ${modules.length} CSS module file(s)`);
  }
  return styles;
}

/** Process `css` as the contents of the file `from`. Collects what the plugins read. */
async function runPostcss(
  { postcss, plugins, options }: LoadedPostcss,
  from: string,
  css: string,
  inputs: StylesheetInputs,
): Promise<PostcssResult> {
  try {
    // The result stands for the file itself, so addresses in it stay as they are.
    const result = await postcss(plugins).process(css, { ...options, from, to: from });
    collectPostcssMessages(result.messages, inputs.files, inputs.dirs);
    return result;
  } catch (error) {
    explainCompiledFile(error, from);
    throw error;
  }
}

/** The CSS of a Sass file is there for the bundler, but not for a plugin that reads files itself. */
function explainCompiledFile(error: unknown, from: string): void {
  if (!(error instanceof Error)) return;
  const { message } = error;
  for (const [name] of message.matchAll(/[^\s'"`()[\]]+\.css\b/g)) {
    const path = resolve(dirname(from), name);
    const source = existsSync(path) ? undefined : sassSourceOf(path);
    if (!source) continue;
    error.message += `\n${path} does not exist, there is only ${source}. PostCSS plugins cannot import Sass. Import it from a script or from another Sass file.`;
    error.stack = error.stack?.replace(message, () => error.message);
    return;
  }
}
