// POST /symbolicate — RN runtime LogBox 가 stack trace 보낼 때 호출. lazy
// sourcemap → consumer → 각 frame 역매핑 + customizeFrame hook + first
// non-bundle frame 의 code frame.

import type { IncomingMessage, ServerResponse } from 'node:http';
import { resolve } from 'node:path';

import { readJsonBody, sendJson } from '../http-utils.ts';
import type { CustomizeFrame } from '../options.ts';
import {
  getCachedSourceMap,
  type PlatformState,
  type PlatformStateRegistry,
} from '../platform-state.ts';
import { postProcessSourceMap } from '../sourcemap.ts';
import {
  applyCustomizeFrame,
  createSourceMapConsumer,
  extractCodeFrame,
  normalizeFrame,
  type SourceMapConsumerLike,
  symbolicateFrame,
  type SymbolicateRequest,
  type SymbolicateResponse,
} from '../symbolicate-source.ts';
import { resolvePlatform } from './_shared.ts';

/** The name under which React Native evaluates the code of an update (`__zntc_apply_update`). */
const UPDATE_PREFIX = 'hmr-update:';

/** Consumers of the maps of the updated modules in a stack, by the file names of its frames. */
async function createUpdateConsumers(
  state: PlatformState,
  stack: SymbolicateRequest['stack'],
): Promise<Map<string, SourceMapConsumerLike>> {
  const consumers = new Map<string, SourceMapConsumerLike>();
  for (const file of new Set(stack.map((frame) => frame.file))) {
    if (!file || file.includes('.bundle')) continue;
    const id = file.startsWith(UPDATE_PREFIX) ? file.slice(UPDATE_PREFIX.length) : file;
    const map = state.handle.getHmrSourceMap(id);
    const consumer = map ? await createSourceMapConsumer(postProcessSourceMap(map)) : null;
    if (consumer) consumers.set(file, consumer);
  }
  return consumers;
}

export function isSymbolicateRoute(pathname: string, method: string | undefined): boolean {
  return pathname === '/symbolicate' && method === 'POST';
}

export async function handleSymbolicateRequest(
  req: IncomingMessage,
  res: ServerResponse,
  url: URL,
  registry: PlatformStateRegistry,
  defaultPlatform: 'ios' | 'android',
  projectRoot: string,
  customizeFrame: CustomizeFrame | undefined,
): Promise<void> {
  let body: SymbolicateRequest;
  try {
    body = await readJsonBody<SymbolicateRequest>(req);
  } catch {
    sendJson(res, 400, { error: 'Invalid JSON body' });
    return;
  }
  const stack = body.stack ?? [];

  const state = resolvePlatform(url, registry, defaultPlatform);
  const sourceMap = getCachedSourceMap(state);

  const debug = process.env.ZNTC_DEBUG_SYMBOLICATE === '1';
  if (debug) {
    process.stderr.write(
      `[zntc:rn-dev:debug] /symbolicate stack[${stack.length}] sourceMap=${sourceMap ? `len=${sourceMap.length}` : 'null'}\n`,
    );
    for (const f of stack.slice(0, 5)) {
      process.stderr.write(
        `[zntc:rn-dev:debug]   in: file=${f.file} line=${f.lineNumber} col=${f.column} method=${f.methodName}\n`,
      );
    }
  }

  const fallback: SymbolicateResponse = {
    stack: stack.map(normalizeFrame),
    codeFrame: null,
  };
  if (!sourceMap) {
    if (debug) process.stderr.write('[zntc:rn-dev:debug]   sourceMap miss → fallback\n');
    sendJson(res, 200, fallback);
    return;
  }

  const consumer = await createSourceMapConsumer(sourceMap);
  if (!consumer) {
    if (debug) process.stderr.write('[zntc:rn-dev:debug]   consumer create fail → fallback\n');
    sendJson(res, 200, fallback);
    return;
  }

  const updates = await createUpdateConsumers(state, stack);
  try {
    const symbolicated = await Promise.all(
      stack.map(async (frame) => {
        const update = updates.get(frame.file ?? '');
        // Its positions mean nothing in the map of the bundle.
        const isUnknownUpdate = !update && frame.file?.startsWith(UPDATE_PREFIX);
        const resolved = isUnknownUpdate
          ? normalizeFrame(frame)
          : symbolicateFrame(update ?? consumer, frame, projectRoot);
        return applyCustomizeFrame(resolved, customizeFrame);
      }),
    );
    // The client names the files of the frames that the map does not know. Only the sources of
    // the bundle may be quoted, not any file of this machine.
    const known = [consumer, ...updates.values()].flatMap((map) => map.sources);
    const sources = new Set(known.map((source) => resolve(projectRoot, source)));
    const own = symbolicated.filter(({ file }) => file !== null && sources.has(file));
    const codeFrame = await extractCodeFrame(own);
    if (debug) {
      for (const f of symbolicated.slice(0, 5)) {
        process.stderr.write(
          `[zntc:rn-dev:debug]   out: file=${f.file} line=${f.lineNumber} col=${f.column} method=${f.methodName}${f.collapse ? ' collapse=true' : ''}\n`,
        );
      }
      process.stderr.write(
        `[zntc:rn-dev:debug]   codeFrame: ${codeFrame ? `${codeFrame.fileName}:${codeFrame.location.row}` : 'null'}\n`,
      );
    }
    sendJson(res, 200, { stack: symbolicated, codeFrame } satisfies SymbolicateResponse);
  } finally {
    consumer.destroy?.();
    for (const update of updates.values()) update.destroy?.();
  }
}
