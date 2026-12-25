// Hermes bytecode of a finished bundle: the same steps that react-native-xcode.sh and the
// Gradle plugin of React Native run after `react-native bundle`.

import { execFile } from 'node:child_process';
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { promisify } from 'node:util';

import { tryResolve } from './rn-constants.ts';

const execFileAsync = promisify(execFile);

const HERMESC_BY_OS: Partial<Record<NodeJS.Platform, string>> = {
  darwin: 'osx-bin/hermesc',
  linux: 'linux64-bin/hermesc',
  win32: 'win64-bin/hermesc.exe',
};

export interface HermesBytecodeInput {
  /** Directory React Native is resolved from. Its version decides about the compiler. */
  projectRoot: string;
  /** The JavaScript bundle. */
  code: string | Uint8Array;
  /** Source map of the bundle. */
  map?: string | Uint8Array;
  /** Keep the bytecode debuggable instead of optimizing it. */
  dev?: boolean;
}

export interface HermesBytecodeOutput {
  bytecode: Uint8Array;
  /** Maps the bytecode to the original sources. Set when the input had a map. */
  map?: string;
}

function reactNativeRoot(projectRoot: string): string {
  const manifest = tryResolve('react-native/package.json', projectRoot);
  if (!manifest) throw new Error(`react-native is not installed in ${projectRoot}`);
  return dirname(manifest);
}

/**
 * Finds the hermesc that belongs to the React Native of a project. Bytecode of another
 * version does not load in the app.
 */
export function findHermesCompiler(projectRoot: string): string {
  const override = process.env.HERMES_CLI_PATH;
  if (override) {
    const path = resolve(projectRoot, override);
    if (existsSync(path)) return path;
    throw new Error(`HERMES_CLI_PATH points to ${path}, which does not exist`);
  }
  const binary = HERMESC_BY_OS[process.platform];
  const root = reactNativeRoot(projectRoot);
  const candidates = [join(root, 'ReactAndroid/hermes-engine/build/hermes/bin/hermesc')];
  if (process.env.REACT_NATIVE_OVERRIDE_HERMES_DIR) {
    candidates.unshift(join(process.env.REACT_NATIVE_OVERRIDE_HERMES_DIR, 'build/bin/hermesc'));
  }
  if (binary) {
    // Up to 0.82 the compiler is part of React Native. 0.82 also depends on an empty
    // hermes-compiler, so the order matters.
    candidates.push(join(root, 'sdks/hermesc', binary));
    try {
      const requireFromRn = createRequire(join(root, 'package.json'));
      const manifest = requireFromRn.resolve('hermes-compiler/package.json');
      candidates.push(join(dirname(manifest), 'hermesc', binary));
    } catch {
      // Not installed. The error below names the other places.
    }
  }
  const found = candidates.find((path) => existsSync(path));
  if (found) return found;
  const { version } = JSON.parse(readFileSync(join(root, 'package.json'), 'utf8'));
  throw new Error(
    `hermesc was not found for react-native ${version}. Looked for:\n` +
      candidates.map((path) => `  ${path}\n`).join('') +
      'Reinstall the dependencies of the project, or set HERMES_CLI_PATH to a hermesc of the same Hermes version.',
  );
}

async function run(name: string, command: string, args: string[]): Promise<void> {
  try {
    await execFileAsync(command, args, { maxBuffer: 64 * 1024 * 1024 });
  } catch (err) {
    const { stderr, message } = err as { stderr?: string; message?: string };
    throw new Error(`${name} failed: ${stderr?.trim() || message}`);
  }
}

/** Metadata of the bundle map that composing drops, although it holds for the result as well. */
function keepMapMetadata(bundleMap: string, composedMap: string): string {
  const from = JSON.parse(bundleMap);
  const to = JSON.parse(composedMap);
  for (const key of ['debugId', 'debug_id', 'sourceRoot']) if (from[key]) to[key] = from[key];
  return JSON.stringify(to);
}

/** Compiles a bundle to Hermes bytecode with the compiler and the scripts of the project. */
export async function compileHermesBytecode(
  input: HermesBytecodeInput,
): Promise<HermesBytecodeOutput> {
  const hermesc = findHermesCompiler(input.projectRoot);
  const dir = mkdtempSync(join(tmpdir(), 'zntc-hermes-'));
  try {
    const source = join(dir, 'bundle.js');
    const output = join(dir, 'bundle.hbc');
    writeFileSync(source, input.code);
    const args = ['-w', '-emit-binary', '-max-diagnostic-width=80', input.dev ? '-Og' : '-O'];
    if (input.map) args.push('-output-source-map');
    await run(hermesc, hermesc, [...args, '-out', output, source]);
    const bytecode = readFileSync(output);
    if (!input.map) return { bytecode };

    const bundleMap = join(dir, 'bundle.js.map');
    const composedMap = join(dir, 'composed.map');
    writeFileSync(bundleMap, input.map);
    const compose = join(reactNativeRoot(input.projectRoot), 'scripts/compose-source-maps.js');
    const composeArgs = [compose, bundleMap, `${output}.map`, '-o', composedMap];
    await run(compose, process.execPath, composeArgs);
    const map = keepMapMetadata(readFileSync(bundleMap, 'utf8'), readFileSync(composedMap, 'utf8'));
    return { bytecode, map };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}
