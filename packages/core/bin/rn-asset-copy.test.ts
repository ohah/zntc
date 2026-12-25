import { afterEach, beforeEach, describe, expect, test } from 'bun:test';
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import {
  buildKeepXml,
  copyRnAssets,
  getAndroidDrawableFolder,
  getAndroidResourceIdentifier,
  IOS_SCALES,
  planRnAssets,
  withoutRegisteredAssets,
} from './rn-asset-copy.mjs';

let dir: string;
let dest: string;

beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), 'zntc-rn-asset-src-'));
  dest = mkdtempSync(join(tmpdir(), 'zntc-rn-asset-dest-'));
});

afterEach(() => {
  rmSync(dir, { recursive: true, force: true });
  rmSync(dest, { recursive: true, force: true });
});

describe('IOS_SCALES', () => {
  test('1/2/3 만 포함', () => {
    expect(IOS_SCALES.has(1)).toBe(true);
    expect(IOS_SCALES.has(2)).toBe(true);
    expect(IOS_SCALES.has(3)).toBe(true);
    expect(IOS_SCALES.has(4)).toBe(false);
    expect(IOS_SCALES.has(0.5)).toBe(false);
  });
});

describe('getAndroidDrawableFolder — Metro scaleToDrawable 매핑', () => {
  test('표준 scale 매핑 (0.75/1/1.5/2/3/4)', () => {
    expect(getAndroidDrawableFolder(0.75)).toBe('drawable-ldpi');
    expect(getAndroidDrawableFolder(1)).toBe('drawable-mdpi');
    expect(getAndroidDrawableFolder(1.5)).toBe('drawable-hdpi');
    expect(getAndroidDrawableFolder(2)).toBe('drawable-xhdpi');
    expect(getAndroidDrawableFolder(3)).toBe('drawable-xxhdpi');
    expect(getAndroidDrawableFolder(4)).toBe('drawable-xxxhdpi');
  });

  test('비표준 scale — `drawable-{round(160*scale)}dpi` fallback', () => {
    expect(getAndroidDrawableFolder(2.5)).toBe('drawable-400dpi');
    expect(getAndroidDrawableFolder(0.5)).toBe('drawable-80dpi');
  });

  test('invalid scale — `drawable-mdpi` default', () => {
    expect(getAndroidDrawableFolder(0)).toBe('drawable-mdpi');
    expect(getAndroidDrawableFolder(-1)).toBe('drawable-mdpi');
    expect(getAndroidDrawableFolder(Number.NaN)).toBe('drawable-mdpi');
  });
});

describe('Metro registered asset helpers', () => {
  test('getAndroidResourceIdentifier — Metro resource identifier 와 동일', () => {
    expect(
      getAndroidResourceIdentifier({
        httpServerLocation: '/assets/src/assets/tableOrder',
        name: 'imgLayoutB',
      }),
    ).toBe('src_assets_tableorder_imglayoutb');
  });
});

describe('buildKeepXml', () => {
  test('drawable resource list 가 keep tools attribute 에 포함', () => {
    const xml = buildKeepXml(['__src_logo', '__src_icon']);
    expect(xml).toContain('tools:keep="@drawable/__src_logo,@drawable/__src_icon"');
    expect(xml).toContain('<?xml version="1.0"');
  });

  test('빈 list — keep="" empty', () => {
    expect(buildKeepXml([])).toContain('tools:keep=""');
  });
});

describe('copyRnAssets — iOS', () => {
  test('등록된 asset 의 IOS_SCALES (1/2/3) variant 만 복사, @4x 제외', async () => {
    mkdirSync(join(dir, 'src/assets'), { recursive: true });
    writeFileSync(join(dir, 'src/assets/logo.png'), 'a');
    writeFileSync(join(dir, 'src/assets/logo@2x.png'), 'b');
    writeFileSync(join(dir, 'src/assets/logo@3x.png'), 'c');

    const copied = await copyRnAssets({
      assetsDest: dest,
      rnPlatform: 'ios',
      assets: [
        {
          httpServerLocation: '/assets/src/assets',
          width: 1,
          height: 1,
          scales: [1, 2, 3, 4],
          hash: 'hash',
          name: 'logo',
          type: 'png',
          fileSystemLocation: join(dir, 'src/assets'),
        },
      ],
    });

    // Metro getAssetDestPathIOS — httpServerLocation 기반 `<dest>/assets/src/assets/<file>`.
    expect(copied).toBe(3);
    expect(existsSync(join(dest, 'assets/src/assets/logo.png'))).toBe(true);
    expect(existsSync(join(dest, 'assets/src/assets/logo@2x.png'))).toBe(true);
    expect(existsSync(join(dest, 'assets/src/assets/logo@3x.png'))).toBe(true);
    expect(existsSync(join(dest, 'assets/src/assets/logo@4x.png'))).toBe(false);
  });

  test.each([
    [[4], 4],
    [[4, 5], 4],
    [[1, 4], 1],
  ])('scales %p ship %p without a native one', (scales, expected) => {
    const assets = [
      {
        name: 'logo',
        type: 'png',
        scales,
        httpServerLocation: '/assets/src',
        fileSystemLocation: dir,
      },
    ];
    const suffix = expected === 1 ? '' : `@${expected}x`;
    expect(planRnAssets({ assetsDest: dest, rnPlatform: 'ios', assets })).toEqual([
      {
        source: join(dir, `logo${suffix}.png`),
        root: dest,
        dest: join(dest, `assets/src/logo${suffix}.png`),
      },
    ]);
  });

  test('images go to the asset catalog, other files next to the bundle', async () => {
    for (const name of ['logo.png', 'logo@2x.png', 'only4@4x.jpg', 'sound.mp3']) {
      writeFileSync(join(dir, name), name);
    }
    const catalog = join(dest, 'RNAssets.xcassets');
    mkdirSync(catalog);
    const at = { httpServerLocation: '/assets/src', fileSystemLocation: dir };
    const options = {
      assetsDest: join(dest, 'app'),
      assetCatalogDest: dest,
      rnPlatform: 'ios',
      assets: [
        { ...at, name: 'logo', type: 'png', scales: [1, 2] },
        { ...at, name: 'only4', type: 'jpg', scales: [4] },
        { ...at, name: 'sound', type: 'mp3', scales: [1] },
      ],
    };
    await copyRnAssets(options);

    expect(readdirSync(catalog).sort()).toEqual(['src_logo.imageset', 'src_only4.imageset']);
    const set = join(catalog, 'src_logo.imageset');
    const { images } = JSON.parse(readFileSync(join(set, 'Contents.json'), 'utf8'));
    expect(images).toEqual([
      { filename: 'src_logo.png', idiom: 'universal', scale: '1x' },
      { filename: 'src_logo@2x.png', idiom: 'universal', scale: '2x' },
    ]);
    expect(readFileSync(join(set, 'src_logo@2x.png'), 'utf8')).toBe('logo@2x.png');
    // A catalog has no 4x, so the file becomes the 3x one.
    expect(readdirSync(join(catalog, 'src_only4.imageset')).sort()).toEqual([
      'Contents.json',
      'src_only4@3x.jpg',
    ]);
    expect(readdirSync(join(dest, 'app/assets/src'))).toEqual(['sound.mp3']);

    rmSync(catalog, { recursive: true });
    await expect(copyRnAssets(options)).rejects.toThrow('asset catalog not found');
  });

  test('등록된 asset 없음 — 0 반환', async () => {
    expect(
      await copyRnAssets({
        assetsDest: dest,
        rnPlatform: 'ios',
        assets: [],
      }),
    ).toBe(0);
  });
});

describe('copyRnAssets — Android', () => {
  test('등록된 asset 만 Metro scaleToDrawable folder + flat naming + keep.xml 로 복사', async () => {
    mkdirSync(join(dir, 'src/assets'), { recursive: true });
    writeFileSync(join(dir, 'src/assets/logo.png'), 'a');
    writeFileSync(join(dir, 'src/assets/logo@2x.png'), 'b');

    const copied = await copyRnAssets({
      assetsDest: dest,
      rnPlatform: 'android',
      assets: [
        {
          httpServerLocation: '/assets/src/assets',
          width: 1,
          height: 1,
          scales: [1, 2],
          hash: 'hash',
          name: 'logo',
          type: 'png',
          fileSystemLocation: join(dir, 'src/assets'),
        },
      ],
    });

    expect(copied).toBe(2);
    expect(existsSync(join(dest, 'drawable-mdpi/src_assets_logo.png'))).toBe(true);
    expect(existsSync(join(dest, 'drawable-xhdpi/src_assets_logo.png'))).toBe(true);

    const xml = readFileSync(join(dest, 'raw/keep.xml'), 'utf-8');
    expect(xml).toContain('@drawable/src_assets_logo');
  });

  test('비-image asset — raw resource 로 복사하고 keep.xml 에 raw ref 포함', async () => {
    mkdirSync(join(dir, 'fonts'), { recursive: true });
    writeFileSync(join(dir, 'fonts/icomoon.ttf'), 'x');

    await copyRnAssets({
      assetsDest: dest,
      rnPlatform: 'android',
      assets: [
        {
          httpServerLocation: '/assets/fonts',
          width: 0,
          height: 0,
          scales: [1],
          hash: 'hash',
          name: 'icomoon',
          type: 'ttf',
          fileSystemLocation: join(dir, 'fonts'),
        },
      ],
    });

    expect(existsSync(join(dest, 'raw/fonts_icomoon.ttf'))).toBe(true);
    const xml = readFileSync(join(dest, 'raw/keep.xml'), 'utf-8');
    expect(xml).toContain('@raw/fonts_icomoon');
  });
});

test('withoutRegisteredAssets drops the hashed copies of registered assets only', () => {
  const assets = [
    {
      name: 'my-logo',
      type: 'png',
      scales: [1, 2],
      httpServerLocation: '',
      fileSystemLocation: '',
    },
  ];
  const paths = [
    'out/main.jsbundle',
    'out/main.jsbundle.map',
    'out/my-logo-0123abcd.png',
    'out/my-logo@2x-0123abcd.png',
    'out/other-0123abcd.png',
    'out/my-logo.png',
  ];
  const kept = withoutRegisteredAssets(
    paths.map((path) => ({ path })),
    assets,
  );
  expect(kept.map(({ path }: { path: string }) => path)).toEqual([
    'out/main.jsbundle',
    'out/main.jsbundle.map',
    'out/other-0123abcd.png',
    'out/my-logo.png',
  ]);
});

describe('copyRnAssets — guards', () => {
  test('assetsDest falsy — 0 반환', async () => {
    expect(
      await copyRnAssets({
        assetsDest: '',
        rnPlatform: 'ios',
        assets: [],
      }),
    ).toBe(0);
  });

  test('assets 배열 누락 — 실패', async () => {
    await expect(copyRnAssets({ assetsDest: dest, rnPlatform: 'ios' } as never)).rejects.toThrow(
      'RN release asset copy requires assets metadata array',
    );
  });
});

test('two registered assets cannot silently replace the same Android output', async () => {
  mkdirSync(join(dir, 'src'), { recursive: true });
  writeFileSync(join(dir, 'src/a-b.png'), 'one');
  writeFileSync(join(dir, 'src/ab.png'), 'two');
  const assets = ['a-b', 'ab'].map((name) => ({
    name,
    scales: [1],
    type: 'png',
    httpServerLocation: '/assets/src',
    fileSystemLocation: join(dir, 'src'),
  }));
  await expect(copyRnAssets({ assetsDest: dest, rnPlatform: 'android', assets })).rejects.toThrow(
    'OutputPathCollision',
  );
  expect(existsSync(join(dest, 'drawable-mdpi/src_ab.png'))).toBe(false);
  expect(existsSync(join(dest, 'raw/keep.xml'))).toBe(false);
});
