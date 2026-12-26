import { readdirSync, realpathSync, symlinkSync } from 'node:fs';
import { dirname, relative } from 'node:path';
import {
  CLI,
  findFreePort,
  join,
  mkdirSync,
  mkdtempSync,
  PROJECT_ROOT,
  readFileSync,
  rmSync,
  RUNTIME,
  spawn,
  tmpdir,
  writeFileSync,
} from '../helpers';
import { APP, type Outcome, type Probe } from './probes';

/** With the option on the command line, with it in the config, or without it. */
export type By = 'flag' | 'config' | 'nothing';

function writeApp(dir: string, name: string, probe: Probe, by: By): void {
  for (const [path, text] of Object.entries({ ...APP, ...probe.files })) {
    mkdirSync(dirname(join(dir, path)), { recursive: true });
    if (text === '->core-js') {
      symlinkSync(
        realpathSync(join(PROJECT_ROOT, 'packages/core/node_modules/core-js')),
        join(dir, path),
      );
    } else if (text.startsWith('->')) symlinkSync(text.slice(2), join(dir, path));
    else writeFileSync(join(dir, path), text);
  }
  const settings = {
    ...probe.with,
    ...(by === 'config' && !probe.code && { [name]: probe.config }),
  };
  if (by === 'config' && probe.code) {
    const text = JSON.stringify(settings)
      .replace(/}$/, `,"${name}":${probe.code}}`)
      .replace('{,', '{');
    writeFileSync(join(dir, 'zntc.config.mjs'), `export default ${text};`);
  } else if (Object.keys(settings).length > 0) {
    writeFileSync(join(dir, 'zntc.config.json'), JSON.stringify(settings));
  }
}

const filesOf = (dir: string): string[] =>
  readdirSync(dir, { recursive: true, withFileTypes: true })
    .filter((entry) => entry.isFile())
    .map((entry) => relative(dir, join(entry.parentPath, entry.name)));

/** Concurrent tests share a few processes, or a small machine would run into the time limits. */
let free = 6;
const waiting: Array<() => void> = [];
async function limited<Result>(work: () => Promise<Result>): Promise<Result> {
  if (free > 0) free--;
  else await new Promise<void>((start) => waiting.push(start));
  try {
    return await work();
  } finally {
    const next = waiting.shift();
    if (next) next();
    else free++;
  }
}

/** Runs `zntc build` or `zntc dev` on the app of a probe. */
export function run(...args: Parameters<typeof runOnce>): Promise<Outcome> {
  return limited(() => runOnce(...args));
}

async function runOnce(
  command: 'build' | 'dev',
  name: string,
  probe: Probe,
  by: By,
  native?: string,
): Promise<Outcome> {
  const dir = realpathSync(mkdtempSync(join(tmpdir(), `zntc-app-option-${name}-`)));
  try {
    writeApp(dir, name, probe, by);
    const inputs = new Set(filesOf(dir));
    const args = [...(native ? [] : [CLI]), command, '.', ...(by === 'flag' ? probe.flag! : [])];
    const port = command === 'dev' ? await findFreePort() : 0;
    // The native server only ever takes the port that it is told.
    if (port) args.push(`--port=${port}`, ...(native ? [] : ['--strict-port']));
    const child = spawn(native ?? RUNTIME, args, {
      cwd: dir,
      env: { ...process.env, NO_COLOR: '1' },
    });
    let stderr = '';
    child.stderr!.on('data', (text) => (stderr += text));
    child.stdout!.on('data', (text) => (stderr += text));
    const ended = new Promise((done) => child.once('close', done));
    let html = '';
    let js = '';
    let map = '';
    if (port) {
      ({ html, js, map } = await fetchPage(
        `http://localhost:${port}`,
        () => child.exitCode === null,
      ));
      child.kill();
    }
    await ended;
    const names = filesOf(dir).filter((each) => !inputs.has(each) && !each.startsWith('.zntc-dev'));
    const read = (pattern: RegExp) =>
      names
        .filter((each) => pattern.test(each))
        .map((each) => readFileSync(join(dir, each), 'utf8'));
    if (!port) {
      js = read(/\.m?js$/).join('\n');
      const page = names.find((each) => /(^|\/)index\.html$/.test(each));
      html = page ? readFileSync(join(dir, page), 'utf8') : '';
    }
    return { js, html, maps: read(/\.map$/).join('\n') + map, names, stderr };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

/** The page of a development server and its script, as soon as both are there. */
async function fetchPage(
  origin: string,
  alive: () => boolean,
): Promise<{ html: string; js: string; map: string }> {
  const get = async (path: string) => {
    const response = await fetch(origin + path, { headers: { accept: 'text/html,*/*' } }).catch(
      () => null,
    );
    return response?.ok ? response.text() : null;
  };
  let page = { html: '', js: '', map: '' };
  for (let i = 0; i < 100 && alive(); i++) {
    const html = (await get('/')) ?? (await get('/sub/'));
    const src = html && /<script type="module" src="([^"]*bundle\.js[^"]*)"/.exec(html)?.[1];
    const js = src ? await get(new URL(src, origin).pathname) : null;
    const map = js && (await get(`${new URL(src!, origin).pathname}.map`));
    if (html) page = { html, js: js ?? '', map: map ?? '' };
    if (js) break;
    await Bun.sleep(50);
  }
  return page;
}
