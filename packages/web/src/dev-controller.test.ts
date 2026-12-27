import { afterEach, beforeEach, describe, expect, test } from 'bun:test';
import {
  linkSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  renameSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from 'node:fs';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { join, relative, sep } from 'node:path';

import {
  createAppDevController,
  prepareAppStyles,
  type PrepareAppStylesOptions,
  recordSassReverseDep,
} from './dev-controller.ts';
import { type PreparedStyles } from './style/prepared.ts';

const fallbackRequire = createRequire(import.meta.url);

let dir: string;

beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), 'zntc-dev-controller-'));
});

afterEach(() => {
  rmSync(dir, { recursive: true, force: true });
});

function touch(rel: string, content = ''): string {
  const path = join(dir, rel);
  mkdirSync(join(path, '..'), { recursive: true });
  writeFileSync(path, content);
  return path;
}

const deps = { fallbackRequire };

function prepare(options?: PrepareAppStylesOptions) {
  const mode = { mode: 'development' };
  return prepareAppStyles(dir, join(dir, 'dist'), mode, 'silent', 'dev', deps, options);
}

/** Everything below the folder of the results, without the path of the application. */
function resultsIn(prepared: PreparedStyles): string[] {
  const place = prepared.place(dir);
  return readdirSync(place, { recursive: true, withFileTypes: true })
    .filter((entry) => entry.isFile())
    .map((entry) => relative(place, join(entry.parentPath, entry.name)).replaceAll(sep, '/'))
    .sort();
}

describe('prepareAppStyles', () => {
  test('postcss config 도 없고 .scss/.module.css 도 없으면 null', async () => {
    touch('src/main.ts', 'console.log(1);');
    expect(await prepare()).toBeNull();
  });

  test('writes the results and nothing else, neither copies nor links of the application', async () => {
    touch('src/main.ts', 'import "./button.module.css"; import "./look.scss";');
    touch('src/button.module.css', '.btn { color: red; }');
    touch('src/plain.css', '.plain { color: red; }');
    touch('src/look.scss', '@use "./tokens"; .look { color: tokens.$c; }');
    touch('src/_tokens.scss', '$c: red;');
    touch('node_modules/dep/index.js');
    for (let i = 0; i < 50; i++) touch(`src/data/file${i}.json`, '{}');
    const link = join(dir, 'src/linked.css');
    symlinkSync(join(dir, 'src/plain.css'), link);
    const { prepared, generated, sources, inputs } = (await prepare())!;
    try {
      const made = [
        'src/_tokens.css',
        'src/_tokens.css.js',
        'src/button.module.css.js',
        'src/button.module.zntc.css',
        'src/look.css',
        'src/look.css.js',
      ];
      expect(resultsIn(prepared)).toEqual(made);
      const entries = readdirSync(prepared.base, { recursive: true, withFileTypes: true });
      expect(entries.filter((entry) => entry.isSymbolicLink())).toEqual([]);
      expect(entries.filter((entry) => entry.isFile())).toHaveLength(made.length);
      expect(generated.map((path) => relative(dir, path).replaceAll(sep, '/')).sort()).toEqual([
        'src/_tokens.css',
        'src/button.module.zntc.css',
        'src/look.css',
      ]);
      const real = realpathSync(dir);
      expect(sources).toContain(join(real, 'src/data/file7.json'));
      expect(sources).not.toContain(join(real, 'node_modules/dep/index.js'));
      expect(sources).toHaveLength(55);
      expect(inputs).toEqual([link]);
    } finally {
      prepared.dispose();
    }
  });

  test('an update keeps the folder and prepares what an edit changes', async () => {
    touch('src/a.module.css', '.a { color: red; }');
    touch('src/b.scss', '@use "./part"; .b { color: part.$c }');
    const part = touch('src/_part.scss', '$c: red;');
    const sassReverseDep = new Map<string, Set<string>>();
    const { prepared } = (await prepare({ sassReverseDep }))!;
    try {
      const update = (...dirtyPaths: string[]) =>
        prepare({ previous: prepared, dirtyPaths, sassReverseDep });
      const read = (name: string) => prepared.read(join(dir, name))?.toString();
      const again = await update();
      expect(again!.prepared).toBe(prepared);

      touch('src/_part.scss', '$c: blue;');
      await update(part);
      expect(read('src/b.css')).toContain('blue');

      // A stylesheet of its own beside a Sass file, which goes again.
      const beside = touch('src/b.css', '.own {}');
      await update(beside);
      expect(read('src/b.css')).toBeUndefined();
      expect(read('src/b.scss.css')).toContain('blue');
      rmSync(beside);
      await update(beside);
      expect(read('src/b.css')).toContain('blue');
      expect(read('src/b.scss.css')).toBeUndefined();

      // A folder that was renamed.
      renameSync(join(dir, 'src'), join(dir, 'lib'));
      await update(join(dir, 'src'), join(dir, 'lib'));
      expect(resultsIn(prepared).filter((name) => !name.startsWith('lib/'))).toEqual([]);
      expect(read('lib/b.css')).toContain('blue');

      rmSync(join(dir, 'lib'), { recursive: true });
      expect(await update(join(dir, 'lib'))).toBeNull();
      expect(resultsIn(prepared)).toEqual([]);
    } finally {
      prepared.dispose();
    }
  });

  test('a new CSS module takes over the old names of a Sass module', async () => {
    touch('card.module.scss', '.first { color: red }');
    const { prepared } = (await prepare())!;
    try {
      const css = touch('card.module.css', '.second { color: blue }');
      await prepare({ previous: prepared, dirtyPaths: [css] });
      const read = (name: string) => prepared.read(join(dir, name))?.toString();
      expect(read('card.module.css.js')).toContain('second');
      expect(read('card.module.zntc.css')).toContain('blue');
      expect(read('card.scss.module.css.js')).toContain('first');
      expect(read('card.scss.module.zntc.css')).toContain('red');
    } finally {
      prepared.dispose();
    }
  });

  test('a failure leaves no folder behind', async () => {
    const left = () =>
      readdirSync(tmpdir()).filter((name) => name.startsWith('zntc-styles-broken'));
    touch('src/a.scss', '.a { color: $missing }');
    const run = prepareAppStyles(dir, join(dir, 'dist'), { mode: 'x' }, 'silent', 'broken', deps);
    await expect(run).rejects.toThrow('Undefined variable');
    expect(left()).toEqual([]);
  });
});

describe('createAppDevController', () => {
  function controller() {
    return createAppDevController({ logLevel: 'silent' }, dir, { mode: 'development' }, deps);
  }

  test.skipIf(process.platform === 'win32')(
    'a CSS alias cannot replace an application input or an earlier mirror',
    async () => {
      const source = touch('entry.js', 'console.log(42)');
      touch('a.css', 'a {color:red}');
      touch('b.css', 'b {color:blue}');
      const first = touch('.zntc-dev/a.css', 'OLD');
      linkSync(source, join(dir, '.zntc-dev/b.css'));
      const c = controller();
      expect(() => c.publishStyles()).toThrow('overwrite input');
      expect(readFileSync(source, 'utf8')).toBe('console.log(42)');
      expect(readFileSync(first, 'utf8')).toBe('OLD');
    },
  );

  test.skipIf(process.platform === 'win32')(
    'generated CSS links are checked before publishing HTML',
    async () => {
      touch('index.html', '<script type="module" src="./src/main.ts"></script>');
      touch('src/main.ts', 'import "./btn.module.css";');
      touch('src/btn.module.css', '.btn { color: red }');
      const html = touch('.zntc-dev/index.html', 'OLD HTML');
      mkdirSync(join(dir, 'elsewhere'));
      symlinkSync(join(dir, 'elsewhere'), join(dir, '.zntc-dev/src'), 'dir');
      const c = controller();
      await expect(c.prepare()).rejects.toThrow('escapes the output directory');
      expect(readFileSync(html, 'utf8')).toBe('OLD HTML');
    },
  );

  // When a folder is renamed, the system may name only the folder.
  test('a stylesheet that the bundler reaches first is prepared', async () => {
    touch('index.html', '<script type="module" src="./src/main.ts"></script>');
    touch('src/main.ts', '');
    touch('src/old/a.scss', '$c: red; .a { color: $c }');
    const c = controller();
    const { preparedStyles } = await c.prepare();
    renameSync(join(dir, 'src/old'), join(dir, 'src/new'));
    expect((await c.updateStyles([join(dir, 'src/new')])).pipeline).toEqual([]);

    const { base, top, root } = preparedStyles!;
    const found = join(root, 'src/new/a.scss');
    expect(c.adoptStyles([], [found], false)).toBe(true);
    expect((await c.updateStyles([])).pipeline).toEqual([join(dir, 'src/new/a.scss')]);
    await c.prepare([]);
    const result = join(base, relative(top, join(root, 'src/new/a.css')));
    expect(readFileSync(result, 'utf8')).toContain('color: red');
    expect(c.adoptStyles([], [found], false)).toBe(false);

    // Nothing is made of a file in such a folder. Asking for it again and again would never end.
    const generated = touch('.zntc-cache/b.scss', '.b { color: red }');
    expect(c.adoptStyles([], [generated], false)).toBe(true);
    await c.prepare([]);
    expect(c.adoptStyles([], [generated], false)).toBe(false);
  });

  test('base / outdir / root 가 정확히 노출', () => {
    const c = createAppDevController(
      { logLevel: 'silent', base: '/app', outdir: join(dir, '.zntc-dev') },
      dir,
      { mode: 'development' },
      deps,
    );
    expect(c.root).toBe(dir);
    expect(c.outdir).toBe(join(dir, '.zntc-dev'));
    expect(c.base).toBe('/app/');
  });

  test('base 누락 시 / 로 default', () => {
    const c = controller();
    expect(c.base).toBe('/');
  });

  test('isPostcssConfig — postcss 표준 config 이름 인식', () => {
    const c = controller();
    expect(c.isPostcssConfig('/x/postcss.config.js')).toBe(true);
    expect(c.isPostcssConfig('/x/postcss.config.cjs')).toBe(true);
    expect(c.isPostcssConfig('/x/.postcssrc.json')).toBe(true);
    expect(c.isPostcssConfig('/x/main.ts')).toBe(false);
  });

  test('isCssOnlyChange — css/scss true, module variant false', () => {
    const c = controller();
    expect(c.isCssOnlyChange('/x/style.css')).toBe(true);
    expect(c.isCssOnlyChange('/x/style.scss')).toBe(true);
    expect(c.isCssOnlyChange('/x/style.sass')).toBe(true);
    // CSS Modules 는 JS proxy 도 재생성 필요 — false (full reload).
    expect(c.isCssOnlyChange('/x/style.module.css')).toBe(false);
    expect(c.isCssOnlyChange('/x/style.module.scss')).toBe(false);
    expect(c.isCssOnlyChange('/x/main.ts')).toBe(false);
  });

  test('isCssLikeChange — CSS / Sass / postcss / CSS Module 전부 true, JS/HTML false (#3801)', () => {
    const c = controller();
    // 일반 CSS / Sass
    expect(c.isCssLikeChange('/x/style.css')).toBe(true);
    expect(c.isCssLikeChange('/x/style.scss')).toBe(true);
    expect(c.isCssLikeChange('/x/style.sass')).toBe(true);
    // CSS Modules / Sass Modules — drain 에서 full pipeline rebuild 가 필요한 케이스
    expect(c.isCssLikeChange('/x/style.module.css')).toBe(true);
    expect(c.isCssLikeChange('/x/style.module.scss')).toBe(true);
    // postcss config
    expect(c.isCssLikeChange('/x/postcss.config.js')).toBe(true);
    // 미지원 확장자 (.less / .styl / .pcss): 코드베이스에 pipeline 없음 → false. drift 가드.
    expect(c.isCssLikeChange('/x/style.less')).toBe(false);
    expect(c.isCssLikeChange('/x/style.styl')).toBe(false);
    expect(c.isCssLikeChange('/x/style.pcss')).toBe(false);
    // JS / HTML / asset — 명확히 false
    expect(c.isCssLikeChange('/x/main.ts')).toBe(false);
    expect(c.isCssLikeChange('/x/index.html')).toBe(false);
    expect(c.isCssLikeChange('/x/data.json')).toBe(false);
  });

  test('isSassOnlyChange — non-module .scss/.sass 만 true', () => {
    const c = controller();
    expect(c.isSassOnlyChange(join(dir, 'style.scss'))).toBe(true);
    expect(c.isSassOnlyChange(join(dir, 'style.sass'))).toBe(true);
    expect(c.isSassOnlyChange(join(dir, 'style.module.scss'))).toBe(false);
    expect(c.isSassOnlyChange(join(dir, 'style.module.sass'))).toBe(false);
    expect(c.isSassOnlyChange(join(dir, 'style.css'))).toBe(false);
    // Only a file that some stylesheet reads can be edited outside the app.
    expect(c.isSassOnlyChange(join(dir, '../shared/_vars.scss'))).toBe(false);
  });

  // #71: 실제 sass @use 컴파일로 reverse-dep 맵이 채워지는지(partial → 그것을 쓰는 root scss).
  test('prepareAppStyles — @use partial 의 reverse-dep 을 채운다(#71)', async () => {
    const style = touch('src/style.scss', "@use './vars';\n.x { color: vars.$c; }\n");
    const vars = touch('src/_vars.scss', '$c: red;\n');
    const sassReverseDep = new Map<string, Set<string>>();
    const result = await prepare({ sassReverseDep });
    // _vars.scss 의 dependent 에 style.scss — partial 변경 시 style 을 재컴파일하도록.
    expect(sassReverseDep.get(vars)?.has(style)).toBe(true);
    // self(style)는 reverse 에서 제외.
    expect(sassReverseDep.has(style)).toBe(false);
    result!.prepared.dispose();
  });

  test('publishBundleCss links what the bundler wrote and reports changes', () => {
    const c = controller();
    const html = () => readFileSync(join(dir, '.zntc-dev/index.html'), 'utf8');
    const hand = '<link rel="stylesheet" href="/hand.css">';
    touch('.zntc-dev/index.html', `<head>${hand}</head>`);
    touch('.zntc-dev/bundle.js');
    touch('.zntc-dev/emitted.css', '.not-imported{}');
    touch('.zntc-dev/__zntc_bundle.css', '.a{}');
    const outputs = ['bundle.js', 'emitted.css', '__zntc_bundle.css'];

    expect(c.publishBundleCss(outputs, [])).toEqual({ linksChanged: true, hrefs: [] });
    expect(html().match(/href="[^"]*"/g)).toEqual([
      'href="/hand.css"',
      'href="/__zntc_bundle.css"',
    ]);
    expect(c.publishBundleCss(outputs, [])).toEqual({ linksChanged: false, hrefs: [] });
    touch('.zntc-dev/__zntc_bundle.css', '.b{}');
    expect(c.publishBundleCss(outputs, [])).toEqual({
      linksChanged: false,
      hrefs: ['/__zntc_bundle.css'],
    });
    expect(c.publishBundleCss(['bundle.js'], [])).toEqual({ linksChanged: true, hrefs: [] });
    expect(html()).toContain(hand);
    expect(html()).not.toContain('__zntc_bundle');
  });

  test('a new route stylesheet needs a reload only when the route was already open', () => {
    const c = controller();
    const main = '__zntc_bundle-main.css';
    const route = '__zntc_bundle-route.css';
    touch('.zntc-dev/index.html', '<head></head>');
    touch(`.zntc-dev/${main}`, '.main{}');
    touch(`.zntc-dev/${route}`, '.route{}');
    c.publishBundleCss([main], []);
    touch(`.zntc-dev/${main}`, '.edited{}');
    const publish = (outputs: string[], requested: string[]) =>
      c.publishBundleCss(outputs, [], 'edit', { page: [main], requested });
    expect(publish([main, route], [route])).toEqual({ linksChanged: false, hrefs: [`/${main}`] });
    expect(publish([main], []).linksChanged).toBe(true);
    expect(publish([main, route], []).linksChanged).toBe(true);
    expect(readFileSync(join(dir, '.zntc-dev/index.html'), 'utf8')).not.toContain(route);
  });

  test('a requested chunk owns its links until the watch session changes', async () => {
    const c = controller();
    const html = () => readFileSync(join(dir, '.zntc-dev/index.html'), 'utf8');
    const page = touch('index.html', '<head></head><script type="module" src="/main.js"></script>');
    touch('main.js', 'console.log("main")');
    await c.prepare();
    const main = '__zntc_bundle-main.css';
    const route = '__zntc_bundle-route.css';
    touch(`.zntc-dev/${main}`, '.main{}');
    touch(`.zntc-dev/${route}`, '.route{}');
    c.publishBundleCss([main], []);
    c.publishBundleCss([main, route], [], 'request');
    expect(html()).toContain(main);
    expect(html()).not.toContain(route);
    await c.updatePage([page]);
    expect(html()).toContain(main);
    expect(html()).not.toContain(route);

    touch(`.zntc-dev/${route}`, '');
    expect(c.publishBundleCss([main, route], [], 'edit')).toEqual({
      linksChanged: false,
      hrefs: [`/${route}`],
      lazyHrefs: new Set([`/${route}`]),
    });
    // The entry can change while the file names stay the same.
    expect(c.publishBundleCss([main, route], []).linksChanged).toBe(true);
    expect(html()).toContain(route);
  });

  /**
   * #4672 — `css-update` 의 href 가 페이지의 `<link>` 와 안 맞으면 클라이언트가 링크를 하나도
   * 못 찾아 **페이지를 통째로 reload** 한다. 번들에 들어간 소스는 번들 CSS 로만 보이고,
   * 그 갱신은 번들러가 다시 빌드한 뒤에 알린다.
   */
  test('#4672 updateStyles leaves stylesheets of the bundle to the bundler', async () => {
    const c = controller();
    const bundled = touch('src/bundled.css', '.a{}');
    const other = touch('src/other.css', '.b{}');
    touch('.zntc-dev/__zntc_bundle.css', '.a{}');
    c.publishBundleCss(['__zntc_bundle.css'], [bundled]);
    expect((await c.updateStyles([bundled])).hrefs).toEqual([]);
    expect((await c.updateStyles([other])).hrefs).toEqual(['/src/other.css']);
    // The copy next to the page is refreshed either way.
    expect(readFileSync(join(dir, '.zntc-dev/src/bundled.css'), 'utf8')).toBe('.a{}');
  });

  test('a deleted stylesheet goes next to the page as well', async () => {
    const c = controller();
    const first = touch('src/first.css', '.a{}');
    const second = touch('src/second.css', '.b{}');
    const copies = () => readdirSync(join(dir, '.zntc-dev/src')).sort().join(' ');
    c.publishStyles();
    expect(copies()).toBe('first.css second.css');
    rmSync(first);
    await c.updateStyles([first]);
    expect(copies()).toBe('second.css');
    rmSync(second);
    touch('src/third.css', '.c{}');
    c.publishStyles();
    expect(copies()).toBe('third.css');
  });

  test('removing a stylesheet keeps a public source map with the same name', async () => {
    touch('index.html', '<script type="module" src="./main.js"></script>');
    touch('main.js');
    touch('public/look.css.map', 'PUBLIC');
    const look = touch('look.css', '.look {}');
    const c = controller();
    await c.prepare();
    c.publishStyles();
    const map = join(dir, '.zntc-dev/look.css.map');
    expect(readFileSync(map, 'utf8')).toBe('PUBLIC');
    rmSync(look);
    await c.updateStyles([look]);
    expect(readFileSync(map, 'utf8')).toBe('PUBLIC');
  });

  test('only source maps written by the controller go with a deleted stylesheet', async () => {
    touch('index.html', '<script type="module" src="./main.js"></script>');
    touch('main.js');
    touch(
      'postcss.config.mjs',
      `export default {
      plugins: [{ postcssPlugin: 'none' }], map: { inline: false }
    };`,
    );
    const first = touch('src/first.css', '.a {}');
    const second = touch('src/second.css', '.b {}');
    touch('.zntc-dev/src/second.css.map', 'OTHER');
    const c = controller();
    await c.prepare();
    c.publishStyles();
    await c.updateStyles([first]);
    const copies = () => readdirSync(join(dir, '.zntc-dev/src')).sort();
    expect(copies()).toEqual(['first.css', 'first.css.map', 'second.css', 'second.css.map']);
    rmSync(first);
    rmSync(second);
    await c.updateStyles([first, second]);
    expect(copies()).toEqual(['second.css.map']);
  });

  test('rebuildScssIncremental — 처리된 적 없는 파일이면 null', async () => {
    const c = controller();
    expect(await c.rebuildScssIncremental(join(dir, 'x.scss'))).toBeNull();
  });
});

describe('recordSassReverseDep (#71)', () => {
  test('reverse-dep 구축 + self 제외 + 누적', () => {
    const map = new Map<string, Set<string>>();
    const style = '/t/style.scss';
    // self(style) 도 포함되지만 reverse 에서 제외돼야 한다.
    recordSassReverseDep(map, style, ['/t/_vars.scss', style]);
    expect(map.get('/t/_vars.scss')?.has(style)).toBe(true);
    expect(map.has(style)).toBe(false); // self 제외 — style 이 자기 자신의 dep 으로 기록되지 않음

    // 다른 root 가 같은 partial 을 import → dependents 누적.
    const theme = '/t/theme.scss';
    recordSassReverseDep(map, theme, ['/t/_vars.scss']);
    expect(map.get('/t/_vars.scss')?.size).toBe(2);
    expect(map.get('/t/_vars.scss')?.has(theme)).toBe(true);
  });
});
