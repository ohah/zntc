import { readdirSync } from 'node:fs';
import { join, parse } from 'node:path';
import { expect } from '../helpers';

export {
  describe,
  test,
  expect,
  spawn,
  execSync,
  mkdtempSync,
  writeFileSync,
  readFileSync,
  rmSync,
  existsSync,
  mkdirSync,
  unlinkSync,
  tmpdir,
  join,
  CLI,
  RUNTIME,
  PROJECT_ROOT,
  waitForServer,
  waitForText,
  findFreePort,
  occupyPort,
  runCli,
} from '../helpers';

export function scriptPathFromHtml(html: string): string {
  const match = html.match(/<script[^>]+src="([^"]+)"/);
  expect(match).not.toBeNull();
  return match![1];
}

/** The file of a build that has this name, apart from the hash in it: `src/main-1a2b3c4d.css`. */
export function builtFile(outdir: string, name: string): string {
  const { dir, name: stem, ext } = parse(name);
  const wanted = new RegExp(`^${stem}-[0-9a-f]{8}\\${ext}$`);
  const found = readdirSync(join(outdir, dir)).filter((file) => wanted.test(file));
  expect(found, `${name} in ${outdir}`).toHaveLength(1);
  return dir ? `${dir}/${found[0]}` : found[0];
}
