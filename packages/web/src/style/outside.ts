import { realpathSync, statSync } from 'node:fs';
import { dirname, join, relative, sep } from 'node:path';
import { fileURLToPath } from 'node:url';

import { isCssModuleFile } from './css-modules.ts';
import {
  findDependentStylesheets,
  isInside,
  type StylesheetInputs,
  toApplicationInputs,
} from './dependencies.ts';
import { prepareStylesheets, type StylePipelineContext } from './pipeline.ts';
import { isCssFile } from './postcss.ts';
import { type PreparedStyles } from './prepared.ts';
import { isCssPreprocessorFile } from './sass.ts';

interface OutsideStyle {
  /** What it was made from, as far as that is known. */
  inputs: StylesheetInputs;
  /** The bundler can use a result, although a later run may have failed. */
  ready: boolean;
  failed: boolean;
}

const noInputs = (): StylesheetInputs => ({ files: new Set(), dirs: new Set() });

export interface OutsideStylesContext extends StylePipelineContext {
  prepared: PreparedStyles;
  outdir: string;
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
  adopt(paths: Iterable<string>, usesPostcss: boolean): boolean {
    const known = this.#styles.size;
    for (const path of paths) {
      const file = this.#nameInApp(path);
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
  release(bundled: Iterable<string>, prepared: PreparedStyles | null): boolean {
    const known = this.#styles.size;
    const used = new Set(Array.from(bundled, (path) => this.#nameInApp(path)));
    for (const [file, { ready, failed }] of this.#styles) {
      if (ready && !failed) continue;
      const names = [file, ...(prepared?.names(file) ?? [])];
      if (!names.some((name) => used.has(name))) this.#styles.delete(file);
    }
    return this.#styles.size < known;
  }

  /** The bundler knows the real path of the application only. */
  #nameInApp(path: string): string {
    return isInside(this.#realRoot, path) ? join(this.#root, relative(this.#realRoot, path)) : path;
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
    const { prepared, outdir } = context;
    if (!isFile(file)) {
      prepared.drop(file);
      // Follow it until a bundle does without it, because it may come back.
      this.#styles.set(file, { inputs: noInputs(), ready: false, failed: false });
      return;
    }
    let inputs = noInputs();
    try {
      const [made] = await prepareStylesheets([file], { ...context, logLevel: 'silent' });
      const { files, dirs } = made!.inputs;
      inputs = { files: new Set([...files, ...made!.sassInputs]), dirs };
      prepared.replace(file, made!.files);
      if (!style.ready) this.#adopted = true;
      style.ready = true;
      style.failed = false;
    } catch (error) {
      style.failed = true;
      noteCulprit(error, file, inputs);
      throw error;
    } finally {
      style.inputs = toApplicationInputs(inputs, this.#root, outdir);
    }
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

export function isFile(path: string): boolean {
  try {
    return statSync(path).isFile();
  } catch {
    return false;
  }
}
