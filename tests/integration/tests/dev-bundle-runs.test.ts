import { afterEach, expect, test } from 'bun:test';
import { spawn, type ChildProcess } from 'node:child_process';
import { runInNewContext } from 'node:vm';

import { findFreePort, waitForServer } from '@zntc/test-helpers';

import { createFixture, killAndWait, ZNTC_BIN, ZNTC_JS_CLI } from './helpers';

// Runs the bundle of a development server the way a browser does.

const clis = [
  ['native', [ZNTC_BIN]],
  ['node', ['node', ZNTC_JS_CLI]],
  ['bun', ['bun', ZNTC_JS_CLI]],
] as const;

let proc: ChildProcess | undefined;
let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  if (proc) await killAndWait(proc);
  await cleanup?.();
  proc = cleanup = undefined;
});

/** What the entry prints, line by line, until there are enough lines. */
async function run(
  [bin, ...args]: readonly string[],
  files: Record<string, string>,
  lines: number,
) {
  const fixture = await createFixture({
    'index.html': '<!doctype html><title>x</title><script type="module" src="/main.js"></script>',
    ...files,
  });
  cleanup = fixture.cleanup;
  const port = await findFreePort();
  proc = spawn(bin!, [...args, 'dev', '.', '--port', String(port)], {
    cwd: fixture.dir,
    stdio: 'ignore',
  });
  await waitForServer(port);
  const origin = `http://localhost:${port}`;
  const code = await (await fetch(`${origin}/bundle.js`)).text();
  const printed: string[] = [];
  runInNewContext(code, { console: { log: (line: string) => printed.push(line) }, setTimeout });
  for (let i = 0; i < 100 && printed.length < lines; i++) await Bun.sleep(10);
  return { printed, origin };
}

for (const [name, cli] of clis) {
  test(`${name} dev: a script can import files`, async () => {
    const image = (text: string) => `<svg xmlns="http://www.w3.org/2000/svg"><!--${text}--></svg>`;
    const large = image('x'.repeat(5000));
    const files = {
      'main.js':
        'import large from "./large.svg"; import small from "./small.svg"; import data from "./data.json";' +
        'console.log(large); console.log(small); console.log(data.value);',
      'large.svg': large,
      'small.svg': image('small'),
      'data.json': '{"value":"json"}',
    };
    const { printed, origin } = await run(cli, files, 3);
    expect(await (await fetch(new URL(printed[0]!, origin))).text()).toBe(large);
    expect(printed[1]).toStartWith('data:image/svg+xml');
    expect(printed[2]).toBe('json');
  });

  test(`${name} dev: import() loads a module when it is reached`, async () => {
    const files = {
      'main.js':
        'console.log("main"); import("./later.js").then((m) => console.log(m.value), (e) => console.log(String(e)));',
      'later.js': 'console.log("later"); export const value = "loaded";',
    };
    const { printed } = await run(cli, files, 3);
    expect(printed).toEqual(['main', 'later', 'loaded']);
  });

  // 브라우저에는 `require` 가 없다.
  test(`${name} dev: a UMD file finds the file that it extends`, async () => {
    const files = {
      'main.js': 'import list from "./list.cjs"; import "./more.cjs"; console.log(list.join());',
      'list.cjs': 'module.exports = ["en"];',
      'more.cjs': `(function (factory) {
        typeof exports === 'object' && typeof require === 'function' ? factory(require('./list.cjs')) : factory([]);
      })((list) => list.push('ko'));`,
    };
    const { printed } = await run(cli, files, 1);
    expect(printed).toEqual(['en,ko']);
  });
}
