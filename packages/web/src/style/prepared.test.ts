import { afterEach, beforeEach, describe, expect, test } from 'bun:test';
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  statSync,
  symlinkSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join, parse, relative } from 'node:path';

import { PreparedStyles } from './prepared.ts';

let workspace: string;
let app: string;
let styles: PreparedStyles;

beforeEach(() => {
  workspace = realpathSync(mkdtempSync(join(tmpdir(), 'zntc-prepared-')));
  app = join(workspace, 'apps/web');
  mkdirSync(app, { recursive: true });
  styles = new PreparedStyles(app, 'dev');
});

afterEach(() => {
  styles.dispose();
  rmSync(workspace, { recursive: true, force: true });
});

const files = (contents: Record<string, string>) =>
  new Map(Object.entries(contents).map(([name, text]) => [join(app, name), text]));

describe('prepared styles', () => {
  test('lie at the path of their sources, in a folder of their own', () => {
    const { top } = styles.describe(false);
    expect(top).toBe(parse(app).root);
    for (const name of [join(app, 'src/a.css'), join(workspace, 'shared/b.css')]) {
      expect(styles.place(name)).toBe(join(styles.base, relative(top, name)));
    }
    styles.replace(join(app, 'src/a.scss'), files({ 'src/a.css': '.a {}' }));
    expect(readFileSync(styles.place(join(app, 'src/a.css')), 'utf8')).toBe('.a {}');
    expect(styles.read(join(app, 'src/a.css'))?.toString()).toBe('.a {}');
    expect(styles.read(join(app, 'src/b.css'))).toBeNull();
    expect(readdirSync(app)).toEqual([]);
  });

  test('new results replace all earlier ones of the same source', () => {
    const source = join(app, 'a.module.scss');
    styles.replace(source, files({ 'a.module.css': '1', 'a.module.css.js': '2' }));
    styles.replace(join(app, 'b.scss'), files({ 'b.css': '3' }));
    styles.replace(source, files({ 'a.scss.module.css': '4' }));
    expect(styles.names(source)).toEqual([join(app, 'a.scss.module.css')]);
    const left = readdirSync(styles.place(app)).sort();
    expect(left).toEqual(['a.scss.module.css', 'b.css']);
    styles.drop(source);
    expect(readdirSync(styles.place(app))).toEqual(['b.css']);
    expect(styles.sources()).toEqual([join(app, 'b.scss')]);
  });

  test('replacing a source leaves results another source took over', () => {
    const sass = join(app, 'card.module.scss');
    const css = join(app, 'card.module.css');
    const script = `${css}.js`;
    styles.replace(sass, files({ 'card.module.css.js': 'old' }));
    styles.replace(css, files({ 'card.module.css.js': 'new' }));
    styles.replace(sass, files({ 'card.scss.module.css.js': 'moved' }));
    expect(styles.read(script)?.toString()).toBe('new');
    styles.drop(css);
    expect(styles.read(script)).toBeNull();
  });

  test('the same contents are not written again, because the bundler watches the files', () => {
    const write = () => styles.replace(join(app, 'a.scss'), files({ 'a.css': 'same' }));
    write();
    const { ino, mtimeNs } = statSync(styles.place(join(app, 'a.css')), { bigint: true });
    write();
    const after = statSync(styles.place(join(app, 'a.css')), { bigint: true });
    expect([after.ino, after.mtimeNs]).toEqual([ino, mtimeNs]);
  });

  test('an application opened through a link has one place for both names', () => {
    const link = join(workspace, 'link');
    symlinkSync(app, link, 'dir');
    const linked = new PreparedStyles(link, 'dev');
    try {
      expect(linked.place(join(link, 'a.css'))).toBe(linked.place(join(app, 'a.css')));
      expect(linked.describe(true)).toMatchObject({ root: app, aliases: [link], plainCss: true });
    } finally {
      linked.dispose();
    }
  });

  test('nothing is left behind', () => {
    styles.replace(join(app, 'a.scss'), files({ 'a.css': '' }));
    styles.dispose();
    expect(existsSync(styles.base)).toBe(false);
    expect(existsSync(app)).toBe(true);
  });
});
