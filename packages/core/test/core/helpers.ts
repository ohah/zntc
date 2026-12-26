import { afterAll as setupAfterAll, beforeAll as setupBeforeAll } from 'bun:test';
import { dirname } from 'node:path';
import { close, init, watch as startWatch } from '../../index';

setupBeforeAll(() => {
  init();
});

setupAfterAll(() => {
  close();
});

export { afterAll, beforeAll, describe, expect, test } from 'bun:test';
export { build, buildAppSync, buildSync, close, init, transpile, vitePlugin } from '../../index';

// These fixtures use an absolute entry in a private temporary directory.
// Native watch otherwise publishes bundle.js and its map in the checkout.
export const watch: typeof startWatch = (options) =>
  startWatch(
    options.outdir || options.outfile
      ? options
      : { ...options, outdir: dirname(options.entryPoints[0]!) },
  );
export type { OutputFile, RollupPlugin, ZntcPlugin } from '../../index';
export {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from 'node:fs';
export { join, resolve } from 'node:path';
export { tmpdir } from 'node:os';

export { ROOT_NODE_MODULES } from './helpers/paths';
export { diagText, expectPluginDiagnostic } from './helpers/diagnostics';
export {
  encodeSourceMapVlq,
  lineOffsetMappings,
  decodeSourceMapVlq,
  decodeSourceMapMappings,
  lookupSourceMapSegment,
  findTextPosition,
  parseBundleMap,
  expectMarkerMappedToSourceLine,
} from './helpers/source-map';
export type { DecodedSourceMapSegment } from './helpers/source-map';
export { runBundleStdout } from './helpers/runtime';
