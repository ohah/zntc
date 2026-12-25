// HMR bridge — PlatformState 의 onRebuild 콜백을 MetroHmrAdapter 의 메시지
// 송출로 연결 + WS path 노출. graph 변경은 reload, module 변경은 update
// sequence (start → update → done), build error 는 error 메시지.
//
// per-module sourceMappingURL 주석 — eval 된 update.code 끝에 라우트 (`/__zntc_hmr_map/`)
// 를 가리키는 주석을 붙여 DevTools 가 lazy fetch 가능 (관심사 분리: emitter
// 가 sourceURL 주입, dev server 가 sourceMappingURL).

import type { IncomingMessage } from 'node:http';
import type { Socket } from 'node:net';

import {
  eventErrors,
  formatErrors,
  type WatchReadyEvent,
  type WatchRebuildEvent,
} from '@zntc/core';

import type { BunHmrClient } from '@zntc/server';

import {
  type AcceptsClient,
  createMetroHmrAdapter,
  type MetroHmrAdapter,
} from '../metro-hmr-adapter.ts';
import { colors, formatLogBadge, logError, logInfo } from './logger.ts';
import type { PlatformState, PlatformStateCallbacks } from './platform-state.ts';

export interface HmrBridgeOptions {
  /** ws path. Metro 호환 default `/hot`. */
  readonly path: string;
  /** rebuild log 출력 비활성 (test 환경). default false. */
  readonly silent?: boolean;
  /** Metro `server.forwardClientLogs` 호환. default true. */
  readonly forwardClientLogs?: boolean;
}

export interface HmrBridge {
  readonly adapter: MetroHmrAdapter;
  readonly callbacks: PlatformStateCallbacks;
  readonly path: string;
  /** http upgrade chain 안에서 호출 (Node) — channel.accept + initial greeting. */
  acceptUpgrade(req: IncomingMessage, socket: Socket): void;
  /**
   * Bun.serve websocket `open(ws)` 에서 호출 — Bun client 등록 + initial greeting.
   * Node 의 `acceptUpgrade` 와 대칭이지만 raw socket 핸드셰이크가 없다 (Bun.serve
   * 의 `server.upgrade(req)` 가 RFC6455 핸드셰이크를 native 로 처리하므로).
   */
  acceptBun(ws: BunHmrClient): void;
  /** Bun.serve websocket `close(ws)` 에서 호출 — Bun client 정리. */
  removeBun(ws: BunHmrClient): void;
  /**
   * Bun.serve websocket `message(ws, msg)` 에서 호출 — client → server text 를
   * incoming 핸들러(register-entrypoints ACK / log forwarding)로 dispatch.
   * Node 경로는 `channel.accept` 의 `socket.on('data')` 가 같은 역할.
   */
  handleBunMessage(ws: BunHmrClient, text: string): void;
  /** RN runtime console.log forwarding 출력 표시 toggle. 새 상태 반환. */
  toggleLogs(): boolean;
}

function annotateUpdates(
  updates: ReadonlyArray<{ id: string; code: string }>,
  platform: 'ios' | 'android',
): Array<{ id: string; code: string }> {
  return updates.map((u) => {
    const sourceMappingURL = `/__zntc_hmr_map/${encodeURIComponent(u.id)}?platform=${platform}`;
    return { ...u, code: `${u.code}\n//# sourceMappingURL=${sourceMappingURL}\n` };
  });
}

/** 연결된 앱들의 platform 과, 지금 각 platform 의 빌드에 있는 오류. */
class PlatformClients {
  private readonly platforms = new WeakMap<object, string>();
  private readonly errors = new Map<string, string>();

  constructor(private readonly adapter: MetroHmrAdapter) {}

  /**
   * 앱이 자기 platform 을 알렸으면 그 platform 의 메시지만 받는다. 다른 platform 의
   * 번들에는 같은 id 의 모듈이라도 다른 파일(`x.android.js`)이 들어 있다.
   */
  of(platform: string): AcceptsClient {
    return (client) => (this.platforms.get(client) ?? platform) === platform;
  }

  /** 오류가 난 뒤에 연결한 앱도 지금 있는 오류를 받는다. */
  join(client: object, platform: string): void {
    this.platforms.set(client, platform);
    const error = this.errors.get(platform);
    if (error !== undefined) this.adapter.sendError(error, (other) => other === client);
  }

  fail(platform: string, error: string): void {
    this.errors.set(platform, error);
    this.adapter.sendError(error, this.of(platform));
  }

  /** 고친 오류가 있었으면 true. */
  repair(platform: string): boolean {
    return this.errors.delete(platform);
  }
}

function buildOnRebuild(
  adapter: MetroHmrAdapter,
  clients: PlatformClients,
  opts: { silent?: boolean } = {},
) {
  const publish = publishRebuild(adapter, clients, opts);
  return (state: PlatformState, event: WatchRebuildEvent): void => {
    publish(state, event);
    const clean = event.success && !event.errors?.length;
    // Undoing the mistake changes no code, but the error screen is still up.
    if (clean && clients.repair(state.platform) && !event.graphChanged && !event.updates?.length) {
      adapter.sendUpdate([], clients.of(state.platform));
    }
    // A bundle with an unresolved import is still published. The import only fails
    // where it runs, so say what is wrong after the app has taken the new code.
    if (event.success && event.errors?.length) {
      const errMsg = formatErrors(event.errors);
      clients.fail(state.platform, errMsg);
      if (!opts.silent) logError(`Build error [${state.platform}]: ${errMsg}`);
    }
  };
}

/** The first build of a platform. The server prints its result. */
function buildOnReady(clients: PlatformClients) {
  return (state: PlatformState, event: WatchReadyEvent): void => {
    const error = state.buildError ?? (event.errors?.length ? formatErrors(event.errors) : null);
    if (error !== null) clients.fail(state.platform, error);
  };
}

function publishRebuild(
  adapter: MetroHmrAdapter,
  clients: PlatformClients,
  opts: { silent?: boolean },
) {
  return (state: PlatformState, event: WatchRebuildEvent): void => {
    const accepts = clients.of(state.platform);
    if (!event.success) {
      const errMsg = state.buildError ?? formatErrors(eventErrors(event));
      clients.fail(state.platform, errMsg);
      if (!opts.silent) logError(`Build failed [${state.platform}]: ${errMsg}`);
      return;
    }
    const changedCount = (event as unknown as { changed?: unknown[] }).changed?.length ?? 0;
    const ms =
      (event as unknown as { phaseDurations?: { total?: number } }).phaseDurations?.total ??
      Date.now() - state.lastRebuildTime;
    // With updates, they already contain the modules that were added.
    if (event.graphChanged && !event.updates?.length) {
      adapter.sendReload(accepts);
      if (!opts.silent) {
        logInfo(
          `Graph changed ${colors.dim}[${state.platform}] (${changedCount} files, ${ms}ms)${colors.reset}, full reload`,
        );
      }
      return;
    }
    if (event.updates && event.updates.length > 0) {
      const annotated = annotateUpdates(
        event.updates as ReadonlyArray<{ id: string; code: string }>,
        state.platform,
      );
      adapter.sendUpdate(annotated, accepts);
      if (!opts.silent) {
        // ZNTC_PROFILE 활성 시에만 phase breakdown(det/grph/lnk/...) 노출. 일반 dev 출력은
        // 간결하게 유지하고, 성능 진단 시 ZNTC_PROFILE=all 로 띄우면 단계별 ms 를 함께 본다.
        const profileOn = process.env.ZNTC_PROFILE != null && process.env.ZNTC_PROFILE !== '';
        const pd = profileOn
          ? (event as unknown as { phaseDurations?: Record<string, number> }).phaseDurations
          : undefined;
        const r = (n?: number) => (n == null ? '-' : n.toFixed(0));
        const bd = pd
          ? ` ${colors.dim}[det=${r(pd.detect)} grph=${r(pd.graph)} lnk=${r(pd.link)} shk=${r(pd.shake)} emt=${r(pd.emit)} dlt=${r(pd.delta)} | gDisc=${r(pd.graphDiscover)} gBld=${r(pd.graphBuild)} eOut=${r(pd.emitOutput)} eMod=${r(pd.emitModulePass)} eCat=${r(pd.emitConcat)}]${colors.reset}`
          : '';
        logInfo(
          `HMR update ${colors.dim}[${state.platform}] ${event.updates.length} module(s) (${ms}ms)${colors.reset}${bd}`,
        );
      }
      return;
    }
    if (!opts.silent && changedCount > 0) {
      logInfo(
        `Rebuilt ${colors.dim}[${state.platform}] (${changedCount} files, ${ms}ms, no code change)${colors.reset}`,
      );
    }
  };
}

/**
 * RN client 메시지 처리 — `hmr:connected` 의 platform 기록 + `register-entrypoints` ACK +
 * `log` forwarding (RN runtime 의 console.log → dev server 터미널). `getLogsEnabled`
 * false 시 출력 skip.
 */
function buildIncomingHandler(
  adapter: MetroHmrAdapter,
  clients: PlatformClients,
  getLogsEnabled: () => boolean,
) {
  // reply 는 channel 이 주입 — Node 는 raw socket 의 text frame, Bun 은 ws.send.
  // 둘 다 plain text 만 받으므로 핸들러는 runtime 무관(ACK_TEXT 그대로 전달).
  return (text: string, reply: (text: string) => void, client: object): void => {
    let msg: { type?: string; platform?: unknown; level?: string; data?: unknown } | null = null;
    try {
      msg = JSON.parse(text);
    } catch {
      return;
    }
    if (!msg || typeof msg.type !== 'string') return;
    if (msg.type === 'hmr:connected') {
      if (typeof msg.platform === 'string') clients.join(client, msg.platform);
      return;
    }
    if (msg.type === 'register-entrypoints') {
      // single-client ACK — broadcast 가 아니라 요청한 client 에게만 응답.
      reply(ACK_TEXT);
      return;
    }
    if (msg.type === 'log') {
      if (!getLogsEnabled()) return;
      const level = typeof msg.level === 'string' ? msg.level : 'log';
      const data = Array.isArray(msg.data) ? msg.data : [msg.data];
      const formatted = data
        .map((arg) => {
          if (typeof arg === 'object' && arg !== null) {
            try {
              return JSON.stringify(arg, null, 2);
            } catch {
              return String(arg);
            }
          }
          return String(arg);
        })
        .join(' ');
      console.log(`${formatLogBadge(level)} ${formatted}`);
      // adapter 가 server-broadcast 하지 않음 — log 는 client→server one-way.
      void adapter;
    }
  };
}

// RN HMR client 의 register-entrypoints 에 대한 ACK payload. 프레이밍(RFC6455
// text frame)은 channel 의 reply 가 담당 — 여기선 plain text 만.
const ACK_TEXT = JSON.stringify({ type: 'bundle-registered' });

export function createHmrBridge(options: HmrBridgeOptions): HmrBridge {
  const adapter = createMetroHmrAdapter();
  const clients = new PlatformClients(adapter);
  const onRebuild = buildOnRebuild(adapter, clients, { silent: options.silent });
  let logsEnabled = options.forwardClientLogs !== false;
  adapter.channel.onIncoming(buildIncomingHandler(adapter, clients, () => logsEnabled));

  return {
    adapter,
    callbacks: { onReady: buildOnReady(clients), onRebuild },
    path: options.path,
    acceptUpgrade(req, socket) {
      adapter.channel.accept(req, socket);
      adapter.sendInitialGreeting((client) => client === socket);
    },
    acceptBun(ws) {
      adapter.channel.addBunClient(ws);
      adapter.sendInitialGreeting((client) => client === ws);
    },
    removeBun(ws) {
      adapter.channel.removeBunClient(ws);
    },
    handleBunMessage(ws, text) {
      adapter.channel.dispatchBunIncoming(ws, text);
    },
    toggleLogs() {
      logsEnabled = !logsEnabled;
      return logsEnabled;
    },
  };
}
