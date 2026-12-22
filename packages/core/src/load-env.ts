/** Node filesystem adapter for the shared Zig environment policy. */
import { join, resolve } from 'node:path';

import { readFileIfExists } from './config-loader.ts';

type Env = Record<string, string>;
type OnInput = (path: string) => void;
type Prefixes = string | string[];

export interface EnvironmentBinding {
  normalizeAppBase(raw: string): string;
  loadEnv(
    mode: string,
    read: (name: string) => string | null,
    options: {
      envPrefixes?: string[] | undefined;
      _shell?: NodeJS.ProcessEnv | undefined;
      html?: Env | undefined;
    },
  ): Env;
  envToDefine(mode: string, baseUrl: string, entries: [string, string][]): Env;
}

export function readEnvironment(
  binding: EnvironmentBinding,
  mode: string,
  envDir: string,
  prefixes?: Prefixes,
  onInput?: OnInput,
  shell?: NodeJS.ProcessEnv,
  html?: Env,
): Env {
  const dir = resolve(envDir);
  return binding.loadEnv(
    mode,
    (name) => {
      const path = join(dir, name);
      onInput?.(path);
      return readFileIfExists(path);
    },
    { envPrefixes: typeof prefixes === 'string' ? [prefixes] : prefixes, _shell: shell, html },
  );
}
