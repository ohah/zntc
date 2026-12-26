// How a build error reads: in the terminal, in the overlay of a page, on the error screen of
// an app. The native side words its text the same way (src/bundler/application/report.zig).

export interface ErrorPlace {
  file?: string;
  /** One-based line. */
  line?: number;
  /** Zero-based column. */
  column?: number;
}

/** A diagnostic of a build result has a `location`, an error of a watch event is flat. */
export interface BuildErrorLike extends ErrorPlace {
  text?: string;
  message?: string;
  location?: ErrorPlace;
  /** The name a module was imported by, when it could not be resolved. */
  specifier?: string;
  /** Where a plugin hook threw. */
  stack?: string;
}

/** The part of a watch event that says what went wrong. */
export interface BuildOutcomeLike {
  success?: boolean;
  hasBlockingErrors?: boolean;
  error?: string;
  errors?: readonly BuildErrorLike[];
  outputError?: string;
}

const MAX_SHOWN = 10;

/** `place` is `file:line:column` as editors write it, or empty. Accepts any thrown value. */
export function describeError(error: unknown): { place: string; message: string } {
  const e = (error ?? {}) as BuildErrorLike;
  const { file, line, column } = e.location ?? e;
  let place = typeof file === 'string' ? file : '';
  if (place && typeof line === 'number') place += `:${line}:${(column ?? 0) + 1}`;
  const message = String(e.text ?? e.message ?? error);
  return { place, message: e.specifier ? `${message} (${e.specifier})` : message };
}

/** `file:line:column: message` */
export function formatError(error: unknown): string {
  const { place, message } = describeError(error);
  return place ? `${place}: ${message}` : message;
}

/** The places of a stack, one per line. Above them engines repeat the message. */
export function stackPlaces(error: unknown): string {
  const lines = String((error as BuildErrorLike | null)?.stack ?? '').split('\n');
  return lines.filter((line) => /^\s*at /.test(line)).join('\n');
}

/** One error per line. */
export function formatErrors(errors: readonly unknown[]): string {
  const lines = errors.slice(0, MAX_SHOWN).map(formatError);
  if (errors.length > MAX_SHOWN) lines.push(`... and ${errors.length - MAX_SHOWN} more`);
  return lines.join('\n');
}

/**
 * Everything a watch event has to report. A failed write and compile errors can come together,
 * and a build that was published can still have errors. A failure always has a reason.
 */
export function eventErrors(event: BuildOutcomeLike): BuildErrorLike[] {
  const errors = [...(event.errors ?? [])];
  if (event.outputError) errors.push({ text: `Output failed: ${event.outputError}` });
  const failed = event.success === false || event.hasBlockingErrors;
  if (failed && !errors.length) errors.push({ text: event.error ?? 'Unknown build error' });
  return errors;
}
