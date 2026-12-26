import { renameSync, symlinkSync } from 'node:fs';
import { dirname } from 'node:path';

import {
  CLI,
  RUNTIME,
  expect,
  findFreePort,
  join,
  mkdirSync,
  mkdtempSync,
  rmSync,
  spawn,
  tmpdir,
  waitForServer,
  writeFileSync,
} from '../helpers';
import { type HmrMessage, waitForHmrBroadcast } from './hmr-wait';

export interface DevApp {
  put(path: string, contents: string): void;
  remove(path: string): void;
  rename(from: string, to: string): void;
  get(path: string): Promise<string>;
  waitFor(path: string, text: string): Promise<string>;
  /** Edit until a matching message arrives. `attempt` keeps retries distinct. */
  edit(change: (attempt: number) => void, type: string): Promise<HmrMessage | undefined>;
  /** The types of all messages of such an edit, up to the matching one. */
  editTypes(change: (attempt: number) => void, type: string): Promise<string[]>;
}

/**
 * Run `zntc dev` on a temporary app made of `files`. The app has a parent
 * directory of its own, so `../` reaches files outside it. `links` maps a path
 * to the target of a symbolic link, `args` are more options for the command.
 */
export async function withDevApp(
  files: Record<string, string>,
  run: (app: DevApp) => Promise<void>,
  { links = {}, args = [] }: { links?: Record<string, string>; args?: string[] } = {},
): Promise<void> {
  const workspace = mkdtempSync(join(tmpdir(), 'zntc-app-dev-live-'));
  const dir = join(workspace, 'app');
  const remove = (path: string) => rmSync(join(dir, path), { recursive: true });
  const put = (path: string, contents: string) => {
    mkdirSync(dirname(join(dir, path)), { recursive: true });
    writeFileSync(join(dir, path), contents);
  };
  for (const [path, contents] of Object.entries(files)) put(path, contents);
  for (const [path, target] of Object.entries(links)) {
    mkdirSync(dirname(join(dir, path)), { recursive: true });
    symlinkSync(target, join(dir, path), 'dir');
  }
  const port = await findFreePort();
  const proc = spawn(RUNTIME, [CLI, 'dev', dir, `--port=${port}`, ...args], { cwd: dir });
  const get = (path: string) => fetch(`http://localhost:${port}${path}`).then((r) => r.text());
  try {
    await waitForServer(port);
    await run({
      put,
      remove,
      rename: (from, to) => renameSync(join(dir, from), join(dir, to)),
      get,
      async waitFor(path, text) {
        const deadline = Date.now() + 5000;
        let body = await get(path);
        while (!body.includes(text) && Date.now() < deadline) {
          await new Promise((r) => setTimeout(r, 50));
          body = await get(path);
        }
        expect(body).toContain(text);
        return body;
      },
      async edit(change, type) {
        return (await waitForHmrBroadcast(port, change, (m) => m.type === type)).result;
      },
      async editTypes(change, type) {
        const { received } = await waitForHmrBroadcast(port, change, (m) => m.type === type);
        return received.map((message) => message.type);
      },
    });
  } finally {
    proc.kill();
    rmSync(workspace, { recursive: true, force: true });
  }
}
