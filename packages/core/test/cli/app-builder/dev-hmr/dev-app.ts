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
  get(path: string): Promise<string>;
  waitFor(path: string, text: string): Promise<string>;
  /** Edit until a matching message arrives. `attempt` keeps retries distinct. */
  edit(change: (attempt: number) => void, type: string): Promise<HmrMessage | undefined>;
}

/** Run `zntc dev` on a temporary app made of `files`. */
export async function withDevApp(
  files: Record<string, string>,
  run: (app: DevApp) => Promise<void>,
): Promise<void> {
  const dir = mkdtempSync(join(tmpdir(), 'zntc-app-dev-live-'));
  const put = (path: string, contents: string) => {
    mkdirSync(dirname(join(dir, path)), { recursive: true });
    writeFileSync(join(dir, path), contents);
  };
  for (const [path, contents] of Object.entries(files)) put(path, contents);
  const port = await findFreePort();
  const proc = spawn(RUNTIME, [CLI, 'dev', dir, `--port=${port}`], { cwd: dir });
  const get = (path: string) => fetch(`http://localhost:${port}${path}`).then((r) => r.text());
  try {
    await waitForServer(port);
    await run({
      put,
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
    });
  } finally {
    proc.kill();
    rmSync(dir, { recursive: true, force: true });
  }
}
