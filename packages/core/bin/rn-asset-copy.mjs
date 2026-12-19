// RN production bundle 의 asset 복사. Metro saveAssets/getAssetDestPath{IOS,Android}
// 호환 경로를 사용한다 — bundler 가 `--asset-registry` 호출 시 emit 한 asset
// metadata (result.rnAssetMetadata) 를 직접 받아 release 산출물을 자동 prune.
// `runRnBundle` 이 dev=false + `--assets-dest` 명시 시 호출.

import { basename, join, resolve } from 'node:path';

/** iOS 가 native 로 인식하는 scale set. 그 외 (`@4x` 등) 는 production bundle 에서 제외. */
export const IOS_SCALES = new Set([1, 2, 3]);

/** Metro scale → Android drawable folder. Metro `assetPathUtils.js` 와 동일. */
const SCALE_TO_DRAWABLE = {
  0.75: 'ldpi',
  1: 'mdpi',
  1.5: 'hdpi',
  2: 'xhdpi',
  3: 'xxhdpi',
  4: 'xxxhdpi',
};

const DRAWABLE_EXT_RE = /\.(gif|jpeg|jpg|png|webp|xml)$/i;

/**
 * Metro 호환 Android drawable folder name. table miss 시 `drawable-{round(160*scale)}dpi`
 * fallback (Metro custom scale). 음수/0 같은 invalid scale 은 `drawable-mdpi` (default).
 */
export function getAndroidDrawableFolder(scale) {
  if (SCALE_TO_DRAWABLE[scale]) return `drawable-${SCALE_TO_DRAWABLE[scale]}`;
  if (Number.isFinite(scale) && scale > 0) return `drawable-${Math.round(160 * scale)}dpi`;
  return 'drawable-mdpi';
}

/**
 * Metro Android resource-identifier sanitize — lowercase, `/` → `_`, non-alnum
 * 제거, `assets_`/`assetsunstable_path_` prefix 제거. `asset.httpServerLocation`
 * 이 항상 `/assets/...` 또는 `/assetsunstable_path/...` 로 시작하므로 prefix
 * 제거가 resource identifier 의 일부.
 */
function metroSanitizeResourceName(rawPath) {
  return rawPath
    .toLowerCase()
    .replace(/\//g, '_')
    .replace(/[^a-z0-9_]/g, '')
    .replace(/^(?:assets|assetsunstable_path)_/, '');
}

export function getAndroidResourceIdentifier(asset) {
  let basePath = asset.httpServerLocation ?? '';
  if (basePath.startsWith('/')) basePath = basePath.slice(1);
  return metroSanitizeResourceName(`${basePath}/${asset.name}`);
}

/** Android `keep.xml` body — drawable/raw 자원 보존 list. */
export function buildKeepXml(drawableNames) {
  const items = drawableNames.map((n) => (n.startsWith('@') ? n : `@drawable/${n}`)).join(',');
  return [
    '<?xml version="1.0" encoding="utf-8"?>',
    `<resources xmlns:tools="http://schemas.android.com/tools" tools:keep="${items}" />`,
    '',
  ].join('\n');
}

function sourceFileForScale(asset, scale) {
  const suffix = scale === 1 ? '' : `@${scale}x`;
  return join(asset.fileSystemLocation, `${asset.name}${suffix}.${asset.type}`);
}

/** Plan the release files before writing the bundle or any of its siblings. */
export function planRnAssets({ assetsDest, rnPlatform, assets }) {
  if (!assetsDest) return [];
  if (!Array.isArray(assets))
    throw new Error('RN release asset copy requires assets metadata array');
  const root = resolve(assetsDest);
  const files = [];
  const keepRefs = new Set();
  for (const asset of assets) {
    for (const scale of asset.scales) {
      const source = sourceFileForScale(asset, scale);
      if (rnPlatform === 'android') {
        const isDrawable = DRAWABLE_EXT_RE.test(`.${asset.type}`);
        const resourceName = getAndroidResourceIdentifier(asset);
        const folder = isDrawable ? getAndroidDrawableFolder(scale) : 'raw';
        files.push({ source, root, dest: join(root, folder, `${resourceName}.${asset.type}`) });
        keepRefs.add(`@${isDrawable ? 'drawable' : 'raw'}/${resourceName}`);
      } else if (IOS_SCALES.has(scale)) {
        const dir = asset.httpServerLocation.slice(1).replace(/\.\.\//g, '_');
        files.push({ source, root, dest: join(root, dir, basename(source)) });
      }
    }
  }
  if (keepRefs.size) {
    files.push({
      root,
      dest: join(root, 'raw', 'keep.xml'),
      contents: Buffer.from(buildKeepXml([...keepRefs].sort())),
    });
  }
  return files;
}

export async function copyRnAssets(options) {
  const files = planRnAssets(options);
  if (!files.length) return 0;
  const { writeOutputArtifacts } = await import('../dist/index.js');
  writeOutputArtifacts([], { entryPoints: [] }, undefined, [], undefined, files);
  return files.filter((file) => 'source' in file).length;
}

export function copyRegisteredAssetsForIos(assets, assetsDest) {
  return copyRnAssets({ assets, assetsDest, rnPlatform: 'ios' });
}

export function copyRegisteredAssetsForAndroid(assets, assetsDest) {
  return copyRnAssets({ assets, assetsDest, rnPlatform: 'android' });
}
