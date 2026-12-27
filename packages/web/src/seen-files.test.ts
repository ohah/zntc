import { afterEach, beforeEach, describe, expect, test } from 'bun:test';
import { mkdirSync, mkdtempSync, renameSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, parse, sep } from 'node:path';

import { entryPathIn } from './entry-path.ts';
import { SeenFiles } from './seen-files.ts';

test('directory entries have the same names as joining each to its parent', () => {
  const tmp = tmpdir();
  for (const parent of [parse(tmp).root, tmp, tmp + sep, tmp + sep + '.', '.', 'src', '..']) {
    const pathOf = entryPathIn(parent);
    for (const name of ['file.ts', '.hidden', '스타일.css']) {
      expect(pathOf(name)).toBe(join(parent, name));
    }
  }
});

describe('SeenFiles', () => {
  let root: string;
  const at = (path: string) => join(root, path);

  beforeEach(() => {
    root = mkdtempSync(join(tmpdir(), 'zntc-seen-'));
    mkdirSync(at('src'));
    writeFileSync(at('src/a.css'), 'one');
  });
  afterEach(() => rmSync(root, { recursive: true, force: true }));

  test('an event for a file that is as it was is no change', () => {
    const seen = new SeenFiles(root, [at('out')]);
    expect(seen.changed(at('src'))).toBe(false);
    expect(seen.changed(at('src/a.css'))).toBe(false);
    writeFileSync(at('src/a.css'), 'three');
    expect(seen.changed(at('src/a.css'))).toBe(true);
    expect(seen.changed(at('src/a.css'))).toBe(false);
  });

  test('a file can appear, be replaced and disappear', () => {
    const seen = new SeenFiles(root, [at('out')]);
    writeFileSync(at('src/b.css'), 'two');
    expect(seen.changed(at('src/b.css'))).toBe(true);
    renameSync(at('src/b.css'), at('src/a.css'));
    expect(seen.changed(at('src/a.css'))).toBe(true);
    expect(seen.changed(at('src/b.css'))).toBe(true);
    expect(seen.changed(at('src/b.css'))).toBe(false);
    rmSync(at('src/a.css'));
    expect(seen.changed(at('src/a.css'))).toBe(true);
    expect(seen.wasThereAtFirst(at('src/a.css'))).toBe(true);
    expect(seen.wasThereAtFirst(at('src/b.css'))).toBe(false);
  });

  test('a file that came and went between two events is no change', () => {
    const seen = new SeenFiles(root, [at('out')]);
    writeFileSync(at('src/4913'), '');
    rmSync(at('src/4913'));
    expect(seen.changed(at('src/4913'))).toBe(false);
  });

  test('finds every change that nobody reported', () => {
    writeFileSync(at('src/b.css'), 'two');
    const seen = new SeenFiles(root, [at('out')]);
    expect(seen.allChanged()).toEqual([]);
    writeFileSync(at('src/a.css'), 'three');
    writeFileSync(at('src/c.css'), 'new');
    rmSync(at('src/b.css'));
    expect(seen.allChanged().sort()).toEqual([at('src/a.css'), at('src/b.css'), at('src/c.css')]);
    expect(seen.allChanged()).toEqual([]);
  });

  test('finds the old and new names of files in a renamed directory exactly once', () => {
    const seen = new SeenFiles(root, []);
    renameSync(at('src'), at('moved'));
    expect(seen.allChanged().sort()).toEqual(['moved', 'moved/a.css', 'src', 'src/a.css'].map(at));
    expect(seen.allChanged()).toEqual([]);
  });

  test('a file reported through a symlink remains tracked across directory scans', () => {
    symlinkSync(at('src'), at('linked'), 'dir');
    const seen = new SeenFiles(root, []);
    expect(seen.changed(at('linked/a.css'))).toBe(true);
    expect(seen.allChanged()).toEqual([]);
    writeFileSync(at('src/a.css'), 'changed');
    expect(seen.allChanged().sort()).toEqual([at('linked/a.css'), at('src/a.css')]);
    expect(seen.allChanged()).toEqual([]);
  });

  test('a file written since reading began is reported only on the first rescan', () => {
    const seen = new SeenFiles(root, [], 0);
    expect(seen.wasThereAtFirst(at('src/a.css'))).toBe(true);
    expect(seen.allChanged()).toEqual([at('src/a.css')]);
    expect(seen.allChanged()).toEqual([]);
  });

  test('does not look at packages and output', () => {
    for (const dir of ['node_modules', '.zntc-dev', 'out', 'src/node_modules']) {
      mkdirSync(at(dir));
      writeFileSync(at(`${dir}/x.js`), '');
    }
    const seen = new SeenFiles(root, [at('out')]);
    for (const dir of ['node_modules', '.zntc-dev', 'out', 'src/node_modules'])
      expect(seen.wasThereAtFirst(at(`${dir}/x.js`))).toBe(false);
  });
});
