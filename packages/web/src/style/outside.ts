import { mkdirSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { dirname, sep } from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  leavePrivateCopy,
  originalPath,
  PREPARED_CSS,
  PREPARED_MODULE,
  preparedPath,
} from '../private-copy.ts';
import { buildCssModuleProxy, isCssModuleFile, scopeCssModule } from './css-modules.ts';
import {
  findDependentStylesheets,
  isInside,
  type StylesheetInputs,
  toApplicationInputs,
} from './dependencies.ts';
import { type NodeRequire } from './loader.ts';
import { collectPostcssMessages, isCssFile, type LoadedPostcss } from './postcss.ts';
import {
  compileSassFile,
  cssPreprocessorOutputPath,
  isCssPreprocessorFile,
  loadSassCompiler,
} from './sass.ts';

interface OutsideStyle {
  /** What it was made from, as far as that is known. */
  inputs: StylesheetInputs;
  /** The bundler can use a result, although a later run may have failed. */
  ready: boolean;
  failed: boolean;
}

const noInputs = (): StylesheetInputs => ({ files: new Set(), dirs: new Set() });

export interface OutsideStylesContext {
  copyRoot: string;
  outdir: string;
  postcss: LoadedPostcss | null;
  logLevel: string | undefined;
  fallbackRequire: NodeRequire;
}

/**
 * Stylesheets from outside the application that it uses. They are processed like its own,
 * with its settings: Sass, then PostCSS, then CSS Modules. Only the bundler knows which
 * ones there are, so it reports them, and starts over once the results are in place.
 */
export class OutsideStyles {
  readonly #root: string;
  readonly #realRoot: string;
  readonly #styles = new Map<string, OutsideStyle>();
  #adopted = false;

  constructor(root: string) {
    this.#root = root;
    this.#realRoot = realpathSync(root);
  }

  /**
   * Take on those among `paths` that nobody has processed. The plain CSS of installed
   * packages is used as published. Returns whether there are new ones.
   */
  adopt(
    paths: Iterable<string>,
    { copyRoot, usesPostcss }: { copyRoot: string | null; usesPostcss: boolean },
  ): boolean {
    const known = this.#styles.size;
    for (const path of paths) {
      const file = copyRoot ? originalPath(copyRoot, path) : path;
      if (this.#styles.has(file) || !isFile(file)) continue;
      if (!isCssFile(file) && !isCssPreprocessorFile(file)) continue;
      const real = realpathSync(file);
      const isPackage = real.split(sep).includes('node_modules');
      if (isInside(this.#realRoot, real) && !isPackage) continue;
      if (isCssFile(file) && !isCssModuleFile(file) && (isPackage || !usesPostcss)) continue;
      this.#styles.set(file, { inputs: noInputs(), ready: false, failed: false });
    }
    return this.#styles.size > known;
  }

  /**
   * Forget those that cannot be processed once a complete bundle does without them. Returns
   * whether there were any.
   */
  release(bundled: Iterable<string>, copyRoot: string | null): boolean {
    const known = this.#styles.size;
    const used = new Set(Array.from(bundled, (p) => (copyRoot ? originalPath(copyRoot, p) : p)));
    for (const [file, { ready, failed }] of this.#styles) {
      if ((!ready || failed) && !used.has(file)) this.#styles.delete(file);
    }
    return this.#styles.size < known;
  }

  has(path: string): boolean {
    return this.#styles.has(path);
  }

  get size(): number {
    return this.#styles.size;
  }

  /** Whether some of them have never been processed, so the bundler cannot use them. */
  get isIncomplete(): boolean {
    return Array.from(this.#styles.values()).some(({ ready }) => !ready);
  }

  /** Whether the bundler has to start over to find new results. Asking resets the answer. */
  takeAdopted(): boolean {
    const adopted = this.#adopted;
    this.#adopted = false;
    return adopted;
  }

  /** Everything whose edit changes a result. */
  inputs(): StylesheetInputs {
    const all = Array.from(this.#styles.values(), ({ inputs }) => inputs);
    return {
      files: new Set([...this.#styles.keys(), ...all.flatMap(({ files }) => [...files])]),
      dirs: new Set(all.flatMap(({ dirs }) => [...dirs])),
    };
  }

  /** Those to process after an edit of `changed`, including all that failed before. */
  stale(changed: readonly string[]): string[] {
    const graph = new Map(Array.from(this.#styles, ([file, { inputs }]) => [file, inputs]));
    const dependent = new Set(findDependentStylesheets(graph, changed));
    return Array.from(this.#styles)
      .filter(([file, { ready, failed }]) => {
        return !ready || failed || dependent.has(file) || changed.includes(file);
      })
      .map(([file]) => file);
  }

  /** Whether an earlier run of one of `files` has failed. */
  hasFailed(files: readonly string[]): boolean {
    return files.some((file) => this.#styles.get(file)?.failed);
  }

  /** Process `files`, or all of them. Throws the first error after trying each. */
  async process(files: readonly string[] | null, context: OutsideStylesContext): Promise<void> {
    const targets = files ?? [...this.#styles.keys()];
    const results = await Promise.allSettled(targets.map((file) => this.#process(file, context)));
    const failure = results.find((result) => result.status === 'rejected');
    if (failure) throw failure.reason;
    if (targets.length > 0 && context.logLevel !== 'silent') {
      console.error(`[styles] processed ${targets.length} file(s) from outside the app`);
    }
  }

  async #process(file: string, context: OutsideStylesContext): Promise<void> {
    const style = this.#styles.get(file);
    if (!style) return;
    const { copyRoot, outdir } = context;
    const result = preparedPath(copyRoot, file);
    if (!isFile(file)) {
      for (const suffix of [PREPARED_CSS, PREPARED_MODULE])
        rmSync(result + suffix, { force: true });
      // Follow it until a bundle does without it, because it may come back.
      this.#styles.set(file, { inputs: noInputs(), ready: false, failed: false });
      return;
    }
    const inputs = noInputs();
    try {
      const { css, script } = await this.#transform(file, result, inputs, context);
      mkdirSync(dirname(result), { recursive: true });
      if (script !== null) update(result + PREPARED_MODULE, script);
      update(result + PREPARED_CSS, css);
      if (!style.ready) this.#adopted = true;
      style.ready = true;
      style.failed = false;
    } catch (error) {
      style.failed = true;
      noteCulprit(error, file, inputs);
      throw error;
    } finally {
      // Plugins can name files in the private copy, which an edit never touches.
      const [mapped] = toApplicationInputs(
        new Map([[file, inputs]]),
        this.#root,
        copyRoot,
        outdir,
        (path) => leavePrivateCopy(copyRoot, path),
      ).values();
      style.inputs = mapped!;
    }
  }

  async #transform(
    file: string,
    result: string,
    inputs: StylesheetInputs,
    { postcss, fallbackRequire }: OutsideStylesContext,
  ): Promise<{ css: string; script: string | null }> {
    let css: string;
    if (isCssPreprocessorFile(file)) {
      const compiled = compileSassFile(
        loadSassCompiler(this.#root, fallbackRequire),
        file,
        this.#root,
      );
      css = compiled.css;
      for (const url of compiled.loadedUrls ?? []) {
        if (url.protocol === 'file:') inputs.files.add(fileURLToPath(url));
      }
    } else {
      css = readFileSync(file, 'utf8');
    }
    const name = cssPreprocessorOutputPath(file);
    if (postcss) {
      const processed = await postcss
        .postcss(postcss.plugins)
        .process(css, { ...postcss.options, from: name, to: result + PREPARED_CSS });
      css = processed.css;
      collectPostcssMessages(processed.messages, inputs.files, inputs.dirs);
    }
    if (!isCssModuleFile(name)) return { css, script: null };
    const scoped = scopeCssModule(this.#root, name, css);
    const script = buildCssModuleProxy(
      result + PREPARED_CSS,
      scoped.mapping,
      result + PREPARED_CSS,
    );
    return { css: scoped.css, script };
  }
}

/**
 * An error ends a run before it has named its inputs. The repair can be an edit of the file
 * the error is in, or a missing file next to it.
 */
function noteCulprit(error: unknown, file: string, { files, dirs }: StylesheetInputs): void {
  const { span, file: named } = (error ?? {}) as { span?: { url?: URL }; file?: unknown };
  let culprit = typeof named === 'string' ? named : file;
  if (span?.url?.protocol === 'file:') culprit = fileURLToPath(span.url);
  files.add(culprit);
  dirs.add(dirname(culprit));
}

// The bundler watches these. Writing the same contents again would start a build.
function update(path: string, contents: string): void {
  if (!isFile(path) || readFileSync(path, 'utf8') !== contents) writeFileSync(path, contents);
}

export function isFile(path: string): boolean {
  try {
    return statSync(path).isFile();
  } catch {
    return false;
  }
}
