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
  let copy: string;

  beforeEach(() => {
    base = realpathSync(mkdtempSync(join(tmpdir(), 'zntc-style-deps-')));
    root = join(base, 'app');
    copy = join(base, 'copy');
    mkdirSync(root);
    mkdirSync(copy);
  });

  afterEach(() => {
    rmSync(base, { recursive: true, force: true });
  });

  test('names files of the private copy by their original path', () => {
    const graph = new Map([
      [join(copy, 'main.css'), inputs([join(copy, 'partial.css')], [join(copy, 'src')])],
    ]);
    expect(toApplicationInputs(graph, root, copy, join(root, '.zntc-dev'))).toEqual(
      new Map([[join(root, 'main.css'), inputs([join(root, 'partial.css')], [join(root, 'src')])]]),
    );
  });

  test('recognizes both spellings of a linked directory', () => {
    const alias = join(base, 'alias');
    symlinkSync(copy, alias);
    const graph = new Map([[join(alias, 'main.css'), inputs([join(copy, 'partial.css')])]]);
    expect(toApplicationInputs(graph, root, alias, join(root, 'dist'))).toEqual(
      new Map([[join(root, 'main.css'), inputs([join(root, 'partial.css')])]]),
    );
  });

  test('keeps inputs outside the application and drops earlier output', () => {
    const shared = join(base, 'shared/tokens.js');
    const graph = new Map([
      [
        join(root, 'main.css'),
        inputs([shared, join(root, 'dist/main.css')], [join(root, 'dist'), join(root, 'src')]),
      ],
    ]);
    expect(toApplicationInputs(graph, root, copy, join(root, 'dist'))).toEqual(
      new Map([[join(root, 'main.css'), inputs([shared], [join(root, 'src')])]]),
    );
  });

  test('names files reached around the private copy by their original path', () => {
    const graph = new Map([
      [join(copy, 'main.css'), inputs(['/around/shared/tokens.css'], ['/around/shared'])],
    ]);
    const restore = (path: string) => path.replace('/around', base);
    expect(toApplicationInputs(graph, root, copy, join(root, 'dist'), restore)).toEqual(
      new Map([
        [join(root, 'main.css'), inputs([join(base, 'shared/tokens.css')], [join(base, 'shared')])],
      ]),
    );
  });

  test('an output directory around the application does not hide its sources', () => {
    const graph = new Map([[join(root, 'main.css'), inputs([join(root, 'partial.css')])]]);
    expect(toApplicationInputs(graph, root, copy, base)).toEqual(graph);
    expect(toApplicationInputs(graph, root, copy, root)).toEqual(graph);
  });
});
