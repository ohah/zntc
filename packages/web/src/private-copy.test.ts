import { afterEach, beforeEach, describe, expect, test } from 'bun:test';
import {
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from 'node:fs';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { dirname, join, relative } from 'node:path';

import {
  blameOriginals,
  cleanupPostcssTempRoot,
  createPrivateCopyRoot,
  leavePrivateCopy,
  linkFallbackPackages,
  linkSurroundings,
  originalPath,
  preparedPath,
} from './private-copy.ts';

let workspace: string;
let app: string;
let copy: string;

function touch(path: string, contents = ''): string {
  const file = join(workspace, path);
  mkdirSync(dirname(file), { recursive: true });
  writeFileSync(file, contents);
  return file;
}

beforeEach(() => {
  workspace = realpathSync(mkdtempSync(join(tmpdir(), 'zntc-private-copy-')));
  app = join(workspace, 'apps/web');
  touch('apps/web/index.html');
  touch('apps/other/main.js', 'OTHER');
  touch('shared/tokens.css', 'TOKENS');
  copy = createPrivateCopyRoot(app, 'dev');
});

afterEach(() => {
  cleanupPostcssTempRoot(copy);
  rmSync(workspace, { recursive: true, force: true });
});

describe('private copy', () => {
  test('is empty and lies next to links to the neighbours of the application', () => {
    expect(existsSync(join(copy, 'index.html'))).toBe(false);
    expect(readFileSync(join(copy, '../other/main.js'), 'utf8')).toBe('OTHER');
    expect(readFileSync(join(copy, '../../shared/tokens.css'), 'utf8')).toBe('TOKENS');
    // A link to the application or a directory above it would lead to originals.
    for (const dir of [copy, dirname(copy), dirname(dirname(copy))]) {
      expect(lstatSync(dir).isSymbolicLink()).toBe(false);
    }
  });

  test('prefers packages installed above the application to the fallback', () => {
    touch('node_modules/dep/index.js', 'module.exports = "workspace";');
    touch('cli/node_modules/dep/index.js', 'module.exports = "fallback";');
    touch('cli/node_modules/tool/index.js', 'module.exports = "fallback";');
    linkSurroundings(copy);
    linkFallbackPackages(copy, join(workspace, 'cli/node_modules'));
    const load = createRequire(join(copy, 'main.js'));
    expect(load('dep')).toBe('workspace');
    expect(load('tool')).toBe('fallback');
  });

  test('links neighbours that appear later', () => {
    touch('fresh/a.css', 'FRESH');
    expect(existsSync(join(copy, '../../fresh'))).toBe(false);
    linkSurroundings(copy);
    linkSurroundings(copy);
    expect(readFileSync(join(copy, '../../fresh/a.css'), 'utf8')).toBe('FRESH');
  });

  test('maps what is reached around it back to the original', () => {
    const outside = join(workspace, 'shared/tokens.css');
    expect(leavePrivateCopy(copy, join(copy, '../../shared/tokens.css'))).toBe(outside);
    expect(leavePrivateCopy(copy, dirname(copy))).toBe(join(workspace, 'apps'));
    for (const path of [join(copy, 'index.html'), copy, outside]) {
      expect(leavePrivateCopy(copy, path)).toBe(path);
    }
  });

  test('keeps what is made of files outside apart from them', () => {
    const installed = join(app, 'node_modules/theme/look.scss');
    for (const source of [join(workspace, 'shared/tokens.css'), installed]) {
      const prepared = preparedPath(copy, source);
      expect(prepared.startsWith(copy) || prepared.startsWith(workspace)).toBe(false);
      for (const suffix of ['.zntc.css', '.zntc.js']) {
        expect(leavePrivateCopy(copy, prepared + suffix)).toBe(source);
      }
    }
    expect(originalPath(copy, join(copy, 'node_modules/theme/look.scss'))).toBe(installed);
    expect(originalPath(copy, installed)).toBe(installed);
  });

  test('errors name the originals', () => {
    const tokens = join(workspace, 'shared/tokens.css');
    const text = [
      join(copy, 'main.js:1:2'),
      join(copy, '../../shared/tokens.css'),
      `${preparedPath(copy, tokens)}.zntc.css`,
      relative(process.cwd(), join(copy, 'a.scss')),
    ].join(' ');
    const error = blameOriginals({ errors: [{ text, location: { file: join(copy, 'a.js') } }] });
    expect(error.errors[0]!.text.split(' ')).toEqual([
      join(app, 'main.js:1:2'),
      tokens,
      tokens,
      relative(process.cwd(), join(app, 'a.scss')),
    ]);
    expect(error.errors[0]!.location.file).toBe(join(app, 'a.js'));
    expect(blameOriginals(new Error(`in ${copy}`)).message).toBe(`in ${app}`);
  });

  test('follows a link to the application', () => {
    const link = join(workspace, 'link');
    symlinkSync(app, link, 'dir');
    const linked = createPrivateCopyRoot(link, 'dev');
    try {
      expect(readFileSync(join(linked, '../../shared/tokens.css'), 'utf8')).toBe('TOKENS');
    } finally {
      cleanupPostcssTempRoot(linked);
    }
  });

  test('is removed without touching what it links to', () => {
    const around = join(copy, '../..');
    cleanupPostcssTempRoot(copy);
    expect(existsSync(around)).toBe(false);
    expect(readFileSync(join(workspace, 'shared/tokens.css'), 'utf8')).toBe('TOKENS');
    expect(readFileSync(join(workspace, 'apps/other/main.js'), 'utf8')).toBe('OTHER');
  });
});
