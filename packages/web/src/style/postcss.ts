import { existsSync } from 'node:fs';
import { basename, join, resolve } from 'node:path';

import { type NodeRequire, requireFromAppRoot } from './loader.ts';

// 순서는 zntc.mjs L892-902 와 동일 — postcss.config.* 이 .postcssrc.* 보다 우선.
// PR #5e 의 redirect 시점까지 양쪽 sync 유지 (#2539).
export const POSTCSS_CONFIG_NAMES: readonly string[] = [
  'postcss.config.mjs',
  'postcss.config.js',
  'postcss.config.cjs',
  'postcss.config.json',
  '.postcssrc',
  '.postcssrc.json',
  '.postcssrc.js',
  '.postcssrc.cjs',
  '.postcssrc.mjs',
];

export const isCssFile = (path: string): boolean => path.endsWith('.css');

export function isPostcssConfigFile(path: string): boolean {
  return POSTCSS_CONFIG_NAMES.includes(basename(path));
}

/** `root` 디렉토리에 postcss config 가 있으면 절대 path 반환, 없으면 null. */
export function findPostcssConfig(root: string): string | null {
  for (const name of POSTCSS_CONFIG_NAMES) {
    const path = join(root, name);
    if (existsSync(path)) return path;
  }
  return null;
}

export interface PostcssMessage {
  type?: string;
  file?: unknown;
  dir?: unknown;
  directory?: unknown;
}

/** postcss result.messages 에서 dep 트래킹용 file/dir 항목을 set 에 누적. */
export function collectPostcssMessages(
  messages: readonly PostcssMessage[] | null | undefined,
  deps: Set<string>,
  dirDeps: Set<string>,
): void {
  if (!messages) return;
  for (const message of messages) {
    if (message.type === 'dependency' && typeof message.file === 'string') {
      deps.add(resolve(message.file));
    }
    if (message.type === 'dir-dependency') {
      const dir =
        (typeof message.dir === 'string' && message.dir) ||
        (typeof message.directory === 'string' && message.directory);
      if (dir) dirDeps.add(resolve(dir));
    }
    if (message.type === 'context-dependency' && typeof message.file === 'string') {
      deps.add(resolve(message.file));
    }
  }
}

export function logPostcssProcessed(
  logLevel: string | undefined,
  count: number,
  configFile: string | null | undefined,
): void {
  if (logLevel === 'silent') return;
  console.error(
    `[postcss] processed ${count} CSS file(s) using ${basename(configFile ?? 'postcss config')}`,
  );
}

export interface LoadedPostcss {
  postcss: (plugins: unknown[]) => {
    process: (input: string, options: unknown) => Promise<PostcssResult>;
  };
  plugins: unknown[];
  options: Record<string, unknown>;
  configFile: string | null;
}

export interface PostcssResult {
  css: string;
  map?: { toString(): string };
  messages?: PostcssMessage[];
}

interface PostcssrcConfig {
  plugins?: unknown[];
  options?: Record<string, unknown>;
  file?: string;
}

interface ConfigEnv {
  mode: string;
}

/**
 * postcss + postcss-load-config 를 app-first / fallback-second 로 require 후
 * config 로드. config 없거나 plugin 0 이면 null.
 *
 * `fallbackRequire` 는 caller 의 CLI context — postcss/postcss-load-config 를
 * app 이 갖지 않을 때 fallback (e.g. ZNTC CLI 의 node_modules).
 */
export async function loadPostcssConfig(
  root: string,
  configEnv: ConfigEnv,
  fallbackRequire: NodeRequire,
  /** issue #3857 /code-review max #1 — postcss / postcss-load-config 의
   *  require base. config search 가 monorepo root 인 경우에도 module require
   *  는 app root 가 정상 (pnpm strict / nohoist 환경에서 monorepo root 에
   *  postcss 미설치 가능). 미지정 시 root 인자 사용 — 기존 동작 유지. */
  requireBase?: string,
  /** Last directory to search. Omitted, the parents of `root` are searched too. */
  stopDir?: string,
): Promise<LoadedPostcss | null> {
  const reqBase = requireBase ?? root;
  const postcssrc = requireFromAppRoot(reqBase, fallbackRequire, 'postcss-load-config') as (
    env: { cwd: string; env: string },
    root: string,
    options?: { stopDir: string },
  ) => Promise<PostcssrcConfig>;
  const search = stopDir === undefined ? undefined : { stopDir };
  const config = await postcssrc({ cwd: root, env: configEnv.mode }, root, search).catch((err) => {
    if ((err as { message?: string })?.message?.includes('No PostCSS Config found')) return null;
    throw err;
  });
  if (!config) return null;
  const plugins = config.plugins ?? [];
  if (plugins.length === 0) return null;
  // CSS Modules and Sass also reach this path in apps with no PostCSS plugins.
  const postcssModule = requireFromAppRoot(reqBase, fallbackRequire, 'postcss') as {
    default?: LoadedPostcss['postcss'];
  } & LoadedPostcss['postcss'];
  const postcss = (postcssModule.default ?? postcssModule) as LoadedPostcss['postcss'];
  return {
    postcss,
    plugins,
    options: config.options ?? {},
    configFile: config.file ?? null,
  };
}

export interface PostcssOverride {
  plugins: unknown[];
  options?: Record<string, unknown>;
  /** issue #3851 — css({root}) 의 root override. postcss module require 의
   *  base. 미지정 시 root 인자 사용. */
  root?: string;
}

/** The PostCSS setup of the application at `root`, or null when it uses none. */
export async function loadAppPostcss(
  root: string,
  configEnv: ConfigEnv,
  logLevel: string | undefined,
  fallbackRequire: NodeRequire,
  override?: PostcssOverride | null,
  /** issue #3857 — css({root}) 단독 명시 시 auto-discover path 의 search base.
   *  override 없을 때 loadPostcssConfig(cssAutoDiscoverRoot ?? root) 로 호출 →
   *  postcss.config 가 monorepo root 에 있고 app 이 sub-package 인 시나리오 cover.
   *  미지정 시 root 인자 사용 — 기존 동작 유지. */
  cssAutoDiscoverRoot?: string | null,
): Promise<LoadedPostcss | null> {
  if (override) {
    // explicit override path. plugins 가 빈 배열이면 PostCSS process 자체 skip
    // (Vite 식 'explicit no-op' — auto-discover 로 fallback 안 함).
    if (override.plugins.length === 0) return null;
    // postcss 자체만 require (app-first / fallback-second).
    // issue #3851 — override.root 가 있으면 그것 use, 아니면 root.
    const requireBase = override.root ?? root;
    let postcssModule: { default?: LoadedPostcss['postcss'] } & LoadedPostcss['postcss'];
    try {
      postcssModule = requireFromAppRoot(
        requireBase,
        fallbackRequire,
        'postcss',
      ) as typeof postcssModule;
    } catch {
      // postcss 미설치. 자동 발견 path 는 silent skip 인데 override path 는
      // 사용자 explicit intent 라 silent 가 silent-bug 가능 — warn 후 skip.
      if (logLevel !== 'silent') {
        console.error('[postcss] override path: postcss require 실패 — skip');
      }
      return null;
    }
    const postcss = (postcssModule.default ?? postcssModule) as LoadedPostcss['postcss'];
    return {
      postcss,
      plugins: override.plugins,
      options: override.options ?? {},
      configFile: null,
    };
  } else {
    // issue #3857 — auto-discover path 의 search base. cssAutoDiscoverRoot
    // (monorepo root 등) 가 있으면 그것 사용, 없으면 root 인자.
    // /code-review max #1: require base 는 app root 유지 (pnpm strict 환경에서
    // monorepo root 에 postcss 미설치 가능 — module resolve 는 app root 기준).
    // A config of the workspace does not apply to the application unless it asks for it.
    const searchDir = cssAutoDiscoverRoot ?? root;
    return loadPostcssConfig(searchDir, configEnv, fallbackRequire, root, searchDir);
  }
}
