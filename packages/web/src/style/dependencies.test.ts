import { afterEach, beforeEach, describe, expect, test } from 'bun:test';
import { mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import {
  findDependentStylesheets,
  type StylesheetGraph,
  toApplicationInputs,
} from './dependencies.ts';

const inputs = (files: string[], dirs: string[] = []) => ({
  files: new Set(files),
  dirs: new Set(dirs),
});

describe('findDependentStylesheets', () => {
  const graph: StylesheetGraph = new Map([
    ['/app/a.css', inputs(['/app/partial.css'])],
    ['/app/b.css', inputs([], ['/app/src'])],
    ['/app/c.css', inputs([])],
  ]);

  test('matches files and everything below a directory', () => {
    expect(findDependentStylesheets(graph, ['/app/partial.css'])).toEqual(['/app/a.css']);
    expect(findDependentStylesheets(graph, ['/app/src/deep/x.js'])).toEqual(['/app/b.css']);
    expect(findDependentStylesheets(graph, ['/app/partial.css', '/app/src/x.js'])).toEqual([
      '/app/a.css',
      '/app/b.css',
    ]);
  });

  test('does not confuse a sibling that shares the directory name as a prefix', () => {
    expect(findDependentStylesheets(graph, ['/app/src-old/x.js'])).toEqual([]);
    expect(findDependentStylesheets(graph, ['/app/other.js'])).toEqual([]);
  });

  test('matches a file whose name starts with dots', () => {
    expect(findDependentStylesheets(graph, ['/app/src/..tokens.js'])).toEqual(['/app/b.css']);
  });
});

describe('toApplicationInputs', () => {
  let base: string;
  let root: string;

  beforeEach(() => {
    base = realpathSync(mkdtempSync(join(tmpdir(), 'zntc-style-deps-')));
    root = join(base, 'app');
    mkdirSync(root);
  });

  afterEach(() => {
    rmSync(base, { recursive: true, force: true });
  });

  test('names files of an application opened through a link as it was given', () => {
    const link = join(base, 'link');
    symlinkSync(root, link);
    const reported = inputs([join(root, 'a.css'), join(link, 'b.css')], [join(root, 'src')]);
    expect(toApplicationInputs(reported, link, join(link, 'dist'))).toEqual(
      inputs([join(link, 'a.css'), join(link, 'b.css')], [join(link, 'src')]),
    );
  });

  test('keeps inputs outside the application and drops earlier output', () => {
    const shared = join(base, 'shared/tokens.js');
    const reported = inputs(
      [shared, join(root, 'dist/main.css')],
      [join(root, 'dist'), join(root, 'src')],
    );
    expect(toApplicationInputs(reported, root, join(root, 'dist'))).toEqual(
      inputs([shared], [join(root, 'src')]),
    );
  });

  test('an output directory around the application does not hide its sources', () => {
    const reported = inputs([join(root, 'partial.css')]);
    expect(toApplicationInputs(reported, root, base)).toEqual(reported);
    expect(toApplicationInputs(reported, root, root)).toEqual(reported);
  });
});
