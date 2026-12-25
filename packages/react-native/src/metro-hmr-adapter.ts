// Metro HMR adapter — `@zntc/server.HmrChannel` 위 thin wrapper. caller (번개
// dev server) 가 RN runtime 의 HMRClient interface 호환 메시지 (`hmr:update-start`
// / `hmr:update` / `hmr:update-done` / `hmr:reload` / `hmr:error`) 를 type-safe
// 하게 송출. revisionId 기반 delta 자체는 caller 가 관리 — adapter 는 메시지
// union 만 통과.

import { readFileSync } from 'node:fs';

import {
  type BunHmrClient,
  createHmrChannel,
  type HmrChannel,
  HMR_RN_MSG,
  type HmrRnErrorBody,
  type HmrRnErrorEntry,
  type HmrRnUpdateModule,
} from '@zntc/server';

import { renderCodeFrame } from './dev-server/code-frame.ts';

// ZNTC error string 의 위치 추출 — `<file>.tsx?:<line>:<col>` 형태. Metro 의
// BuildError 의 file:line:col 과 같은 형식으로 정규화 — RN LogBox 의 source link.
const ZNTC_LOCATION_RE = /([^\s]+\.[cm]?[jt]sx?):(\d+):(\d+)/;
// A path at the start of a line may contain spaces.
const LINE_LOCATION_RE = /^((?:\/|[A-Za-z]:[\\/])[^\n:]*\.(?:[cm]?[jt]sx?|json)):(\d+):(\d+)/m;

/**
 * ZNTC build error → Metro 호환 `BuildError` body 로 변환. 위치가 있으면 message 는
 * LogBox 가 문법 오류로 알아보는 모양이다: `SyntaxError: <file>: <text> (<line>:<column>)`,
 * 빈 줄, 코드. 이 모양의 column 은 0 부터 센다. 위치가 없으면 message 를 그대로 쓴다.
 */
export function formatBuildError(message: string): HmrRnErrorBody {
  const match = message.match(LINE_LOCATION_RE) ?? message.match(ZNTC_LOCATION_RE);
  if (!match) return { type: 'BuildError', message, errors: [{ description: message }] };
  const filename = match[1]!;
  const lineNumber = Number.parseInt(match[2]!, 10);
  const column = Number.parseInt(match[3]!, 10);
  const entry: HmrRnErrorEntry = { description: message, filename, lineNumber, column };
  const code = readCode(filename, lineNumber, column - 1);
  if (code === null) return { type: 'BuildError', message, errors: [entry] };
  const rest = message.slice(match.index! + match[0].length).split('\n', 1)[0]!;
  // LogBox takes the last ": " as the end of the file name.
  const text = rest.replace(/^:?\s*/, '').replaceAll(': ', ':\u00a0');
  return {
    type: 'BuildError',
    message: `SyntaxError: ${filename}: ${text} (${lineNumber}:${code.column})\n\n${code.frame}`,
    errors: [entry],
  };
}

/** `byteColumn` counts UTF-8 bytes, the result counts characters as editors do. */
function readCode(
  filename: string,
  line: number,
  byteColumn: number,
): { frame: string; column: number } | null {
  try {
    const source = readFileSync(filename, 'utf-8');
    const text = Buffer.from(source.split('\n')[line - 1] ?? '');
    const column = text.subarray(0, byteColumn).toString().length;
    const frame = renderCodeFrame(source, line, column);
    return frame === null ? null : { frame, column };
  } catch {
    return null;
  }
}

export interface MetroHmrAdapter {
  /**
   * 내부 HmrChannel — caller 가 직접 `accept(req, socket)` (Node http upgrade)
   * 또는 `addBunClient(ws)` (Bun.serve websocket) 로 lifecycle 등록. adapter
   * 는 send 만 wrapping 하므로 channel 자체에 직접 접근 가능.
   */
  readonly channel: HmrChannel;
  /**
   * Initial connection 직후 송출 — `update-start{isInitialUpdate:true}` →
   * `update-done` sequence. RN runtime 의 'Refreshing...' 배너 회피용. caller
   * 가 새 client connection 후 한 번 호출. update-start 는 오류 화면을 지우므로 이미
   * 연결된 앱에는 보내지 않는다.
   *
   * 여기와 아래 함수들은 `accepts` 를 주면 그것이 true 를 돌려준 client 에게만 보낸다.
   */
  sendInitialGreeting(accepts?: AcceptsClient): void;
  /** Module delta 송출. caller 가 revisionId 따라 modules 배열 구성. */
  sendUpdate(modules: readonly HmrRnUpdateModule[], accepts?: AcceptsClient): void;
  /** RN runtime 의 `__zntc_reload()` 또는 `location.reload()` 호출. */
  sendReload(accepts?: AcceptsClient): void;
  /** RN runtime 이 문법 오류 화면을 띄운다. 다음 update 가 화면을 닫는다. */
  sendError(message: string, accepts?: AcceptsClient): void;
}

export type AcceptsClient = (client: object) => boolean;

export function createMetroHmrAdapter(): MetroHmrAdapter {
  const channel = createHmrChannel();

  return {
    channel,
    sendInitialGreeting(accepts) {
      channel.broadcast({ type: HMR_RN_MSG.UpdateStart, isInitialUpdate: true }, accepts);
      channel.broadcast({ type: HMR_RN_MSG.UpdateDone }, accepts);
    },
    sendUpdate(modules, accepts) {
      channel.broadcast({ type: HMR_RN_MSG.UpdateStart }, accepts);
      channel.broadcast({ type: HMR_RN_MSG.Update, modules: [...modules] }, accepts);
      channel.broadcast({ type: HMR_RN_MSG.UpdateDone }, accepts);
    },
    sendReload(accepts) {
      channel.broadcast({ type: HMR_RN_MSG.Reload }, accepts);
    },
    sendError(message, accepts) {
      channel.broadcast(
        { type: HMR_RN_MSG.Error, message, body: formatBuildError(message) },
        accepts,
      );
    },
  };
}

export type { BunHmrClient, HmrChannel, HmrRnUpdateModule };
