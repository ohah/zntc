import type { IncomingMessage } from 'node:http';
import type { Socket } from 'node:net';

import {
  HMR_MSG,
  type HmrError,
  type HmrErrorMessage,
  type HmrMessage,
  type HmrRnMessage,
  normalizeHmrErrors,
} from './protocol.ts';
import { buildHandshakeResponse, parseTextFrame, writeTextFrame } from './ws-frame.ts';

/**
 * Bun.serve `WebSocket` 의 최소 표면. Bun runtime 의 ws 객체와 호환.
 * Node 의 raw socket 은 별도 path (`accept`) 에서 처리.
 */
export interface BunHmrClient {
  send(text: string): void;
}

/**
 * Client → server 메시지 callback. 두 번째 인자 `reply` 로 *그 client 에게만*
 * 단일 응답을 보낼 수 있다 (예: `register-entrypoints` ACK). Node 든 Bun 이든
 * 동일 시그니처 — runtime 차이(raw socket frame vs Bun ws.send)는 channel 이
 * reply 구현으로 흡수한다. caller 는 plain text 만 넘기면 됨. `client` 는 보낸
 * client 를 가리키는 값으로, `broadcast` 의 `accepts` 가 같은 값을 받는다.
 */
export type HmrIncomingHandler = (
  text: string,
  reply: (text: string) => void,
  client: object,
) => void;

export interface HmrChannel {
  /** Node `http.Server` 의 `'upgrade'` 이벤트 핸들러로 사용. */
  accept(req: IncomingMessage, socket: Socket): void;
  /** Bun.serve 의 WebSocket client 등록. */
  addBunClient(ws: BunHmrClient): void;
  removeBunClient(ws: BunHmrClient): void;
  /**
   * Bun.serve websocket 의 `message(ws, msg)` 에서 호출 — client → server text
   * 를 등록된 incoming 핸들러로 dispatch. reply 는 `ws.send` 로 연결돼 단일
   * client 응답(ACK 등)이 그 Bun client 에게만 간다. Node 경로는 `accept` 의
   * `socket.on('data')` 가 동일 역할 — 이쪽은 Bun 전용 진입점.
   */
  dispatchBunIncoming(ws: BunHmrClient, text: string): void;
  /**
   * Client → server text frame 핸들러 등록. RN HMR client 가 보내는
   * `register-entrypoints` / `log` 메시지 처리에 사용. 한 channel 에 여러 핸들러
   * 등록 가능 — 모두 호출됨.
   */
  onIncoming(handler: HmrIncomingHandler): void;
  /**
   * 모든 client (Node + Bun) 에 메시지 송출. web overlay 의 `HmrMessage` 또는
   * RN Metro 호환 `HmrRnMessage` (#2540) 모두 허용. send impl 은 JSON.stringify
   * 만 — 메시지 schema 검증은 caller 책임 (type-safe 호출). `accepts` 를 주면
   * 그것이 true 를 돌려준 client 에게만 보낸다.
   */
  broadcast(message: HmrMessage | HmrRnMessage, accepts?: (client: object) => boolean): void;
  /** Build error 를 전체 broadcast + 새 connection 에도 자동 송출. */
  reportError(errors: readonly unknown[] | unknown): void;
  /** 런타임 throw 를 stack 추출해 reportError 로 전달. */
  reportThrownError(error: unknown): void;
  /** 현재 latched error 해제. */
  clearError(): void;
  /** Test 전용 — 현재 등록된 client 수. production 사용 비추. */
  readonly clientCount: number;
}

interface WithStack {
  stack?: unknown;
  message?: unknown;
}

function extractErrorText(error: unknown): string {
  // zntc.mjs parity (L1169): truthy chain — 빈 string 은 다음 fallback 으로 떨어짐.
  const e = (error ?? {}) as WithStack;
  return (
    (typeof e.stack === 'string' && e.stack) ||
    (typeof e.message === 'string' && e.message) ||
    String(error)
  );
}

export function createHmrChannel(): HmrChannel {
  const nodeSockets = new Set<Socket>();
  const bunClients = new Set<BunHmrClient>();
  const incomingHandlers: HmrIncomingHandler[] = [];
  const connectedText = JSON.stringify({ type: HMR_MSG.Connected } satisfies HmrMessage);
  let currentError: HmrErrorMessage | null = null;
  // Latched error text 캐시 — N client 마다 N+1 stringify 회피 (`connected` 와 동일 패턴).
  let currentErrorText: string | null = null;

  function broadcastText(text: string, accepts?: (client: object) => boolean): void {
    for (const socket of nodeSockets) if (!accepts || accepts(socket)) writeTextFrame(socket, text);
    for (const ws of bunClients) if (!accepts || accepts(ws)) ws.send(text);
  }

  function greetNode(socket: Socket): void {
    writeTextFrame(socket, connectedText);
    if (currentErrorText) writeTextFrame(socket, currentErrorText);
  }

  function greetBun(ws: BunHmrClient): void {
    ws.send(connectedText);
    if (currentErrorText) ws.send(currentErrorText);
  }

  return {
    accept(req, socket) {
      const key = req.headers['sec-websocket-key'];
      if (typeof key !== 'string') {
        socket.destroy();
        return;
      }
      socket.write(buildHandshakeResponse(key));
      nodeSockets.add(socket);
      // Client → server text frame parsing — incremental (한 frame 이 여러
      // chunk 로 나뉘어 올 수 있어 buffer 누적). caller 가 onIncoming 미등록이면
      // parsing 자체 skip (overhead 0).
      let recvBuffer: Buffer = Buffer.alloc(0);
      socket.on('data', (chunk: Buffer) => {
        if (incomingHandlers.length === 0) return;
        recvBuffer = (
          recvBuffer.length === 0 ? chunk : Buffer.concat([recvBuffer, chunk])
        ) as Buffer;
        // Node 경로의 reply — 이 socket 에만 text frame 으로 단일 응답. Bun 경로
        // (dispatchBunIncoming) 의 ws.send 와 동일 역할이라 핸들러는 runtime 무관.
        const reply = (text: string): void => writeTextFrame(socket, text);
        while (recvBuffer.length > 0) {
          const parsed = parseTextFrame(recvBuffer);
          if (!parsed) break;
          recvBuffer = recvBuffer.subarray(parsed.consumed);
          for (const handler of incomingHandlers) {
            try {
              handler(parsed.text, reply, socket);
            } catch {
              /* swallow user errors */
            }
          }
        }
      });
      socket.on('close', () => nodeSockets.delete(socket));
      socket.on('error', () => nodeSockets.delete(socket));
      greetNode(socket);
    },
    addBunClient(ws) {
      bunClients.add(ws);
      greetBun(ws);
    },
    removeBunClient(ws) {
      bunClients.delete(ws);
    },
    dispatchBunIncoming(ws, text) {
      if (incomingHandlers.length === 0) return;
      // reply → 이 Bun client 에게만 plain text send (Node 의 socket frame 과 대칭).
      const reply = (out: string): void => ws.send(out);
      for (const handler of incomingHandlers) {
        try {
          handler(text, reply, ws);
        } catch {
          /* swallow user errors */
        }
      }
    },
    onIncoming(handler) {
      incomingHandlers.push(handler);
    },
    broadcast(message, accepts) {
      broadcastText(JSON.stringify(message), accepts);
    },
    reportError(errors) {
      currentError = {
        type: HMR_MSG.Error,
        errors: normalizeHmrErrors(errors as HmrError[]),
        timestamp: Date.now(),
      };
      currentErrorText = JSON.stringify(currentError);
      broadcastText(currentErrorText);
    },
    reportThrownError(error) {
      this.reportError([{ text: extractErrorText(error) }]);
    },
    clearError() {
      currentError = null;
      currentErrorText = null;
    },
    get clientCount() {
      return nodeSockets.size + bunClients.size;
    },
  };
}
