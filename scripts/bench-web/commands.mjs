// How each bundler is started. A command gets the settings of configs/settings.mjs in BENCH.
import * as fs from 'node:fs';
import { join } from 'node:path';

/** The script or program behind a name in node_modules/.bin. */
const bin = (dir, name) => fs.realpathSync(join(dir, 'node_modules/.bin', name));
const node = (script, ...args) => [process.execPath, script, ...args];
const native = (dir, scope, prefix, file) => {
  const own = fs
    .readdirSync(join(dir, 'node_modules', scope))
    .find((name) => name.startsWith(`${prefix}${process.platform}-`));
  return join(dir, 'node_modules', scope, own, 'bin', file);
};
const config = (dir, name) => join(dir, 'configs', name);
const NODE_ENV = 'process.env.NODE_ENV="production"';

const zntcBuild = (dir, s) => {
  const zntc = join(dir, 'node_modules/@zntc/core/bin/zntc.mjs');
  const flags = [
    '--outdir',
    s.out,
    ...(s.minify ? ['--minify'] : []),
    ...(s.sourcemap ? ['--sourcemap'] : []),
    ...(s.cache ? [`--cache-dir=${s.cache}`] : []),
    '--target=es2022',
    '--legal-comments=none',
  ];
  return { zntc, flags };
};
const zntcBundle = (dir, s) => {
  const { zntc, flags } = zntcBuild(dir, s);
  const platform = s.library ? 'node' : 'browser';
  return node(
    zntc,
    'bundle',
    ...Object.values(s.entries),
    ...flags,
    '--format=esm',
    '--splitting',
    `--platform=${platform}`,
    '--jsx=automatic',
    `--define:${NODE_ENV}`,
  );
};
const parcel = (script, flags) => (dir, s) =>
  node(
    script(dir),
    'build',
    ...(s.html ? [s.html] : Object.values(s.entries)),
    '--dist-dir',
    s.out,
    ...flags(dir, s),
    ...(s.minify ? [] : ['--no-optimize']),
    ...(s.sourcemap ? [] : ['--no-source-maps']),
    '--log-level',
    'error',
  );

const bunFlags = (s) => [
  'build',
  ...(s.html ? [s.html] : Object.values(s.entries)),
  `--outdir=${s.out}`,
  `--target=${s.library ? 'node' : 'browser'}`,
  '--splitting',
  ...(s.minify ? ['--minify'] : []),
  ...(s.sourcemap ? ['--sourcemap=linked'] : []),
  '--define',
  'process.env.NODE_ENV:"production"',
];

/** A production build. */
export const BUILD = {
  zntc: (dir, s) => {
    if (!s.html) return zntcBundle(dir, s);
    const { zntc, flags } = zntcBuild(dir, s);
    return node(zntc, 'build', s.root, ...flags, '--jsx=automatic');
  },
  esbuild: (dir, s) => {
    if (s.worker) return node(config(dir, 'esbuild.build.mjs'));
    return [
      native(dir, '@esbuild', '', 'esbuild'),
      ...Object.values(s.entries),
      '--bundle',
      '--splitting',
      '--format=esm',
      `--platform=${s.library ? 'node' : 'browser'}`,
      '--target=es2022',
      '--jsx=automatic',
      '--loader:.svg=file',
      '--loader:.png=file',
      '--legal-comments=none',
      '--log-level=error',
      `--define:${NODE_ENV}`,
      `--outdir=${s.out}`,
      ...(s.minify ? ['--minify'] : []),
      ...(s.sourcemap ? ['--sourcemap'] : []),
    ];
  },
  rolldown: (dir) => node(bin(dir, 'rolldown'), '-c', config(dir, 'rolldown.config.mjs')),
  rspack: (dir) => node(bin(dir, 'rspack'), 'build', '-c', config(dir, 'rspack.config.mjs')),
  bun: (dir, s) => [
    native(dir, '@oven', 'bun-', 'bun'),
    ...(s.worker ? [config(dir, 'bun.build.mjs')] : bunFlags(s)),
  ],
  vite: (dir) => node(bin(dir, 'vite'), 'build', '-c', config(dir, 'vite.config.mjs')),
  webpack: (dir) => node(bin(dir, 'webpack'), 'build', '-c', config(dir, 'webpack.config.mjs')),
  // The usual heap of Node.js is not enough for it in the larger projects.
  rollup: (dir) =>
    node('--max-old-space-size=12288', bin(dir, 'rollup'), '-c', config(dir, 'rollup.config.mjs')),
  rsbuild: (dir) => node(bin(dir, 'rsbuild'), 'build', '-c', config(dir, 'rsbuild.config.mjs')),
  parcel: parcel(
    (dir) => bin(dir, 'parcel'),
    (dir, { cache }) => [
      '--config',
      config(dir, 'parcelrc.json'),
      ...(cache ? ['--cache-dir', cache] : ['--no-cache']),
    ],
  ),
  parcel3: parcel(
    (dir) => join(dir, 'node_modules/parcel3/bin/parcel'),
    () => [],
  ),
};

/** These keep something on disk that makes the next build faster, if they are asked to. */
export const HAS_CACHE = new Set(['zntc', 'rspack', 'webpack', 'rsbuild', 'parcel']);

/** These write the page of an application themselves. For the others, bench-web.mjs writes it. */
export const WRITES_PAGE = new Set([
  'zntc',
  'bun',
  'vite',
  'rspack',
  'webpack',
  'rsbuild',
  'parcel',
  'parcel3',
]);

/** The development server. Rolldown and Rollup have none. */
export const DEV = {
  zntc: (dir, s) =>
    node(
      join(dir, 'node_modules/@zntc/core/bin/zntc.mjs'),
      'dev',
      s.root,
      '--outdir',
      s.out,
      `--port=${s.port}`,
      '--host=127.0.0.1',
      '--jsx=automatic',
    ),
  esbuild: (dir) => node(config(dir, 'esbuild.serve.mjs')),
  rspack: (dir) => node(bin(dir, 'rspack'), 'serve', '-c', config(dir, 'rspack.config.mjs')),
  bun: (dir, s) => [native(dir, '@oven', 'bun-', 'bun'), '--port', String(s.port), s.html],
  vite: (dir) => node(bin(dir, 'vite'), '-c', config(dir, 'vite.config.mjs')),
  webpack: (dir) => node(bin(dir, 'webpack'), 'serve', '-c', config(dir, 'webpack.config.mjs')),
  rsbuild: (dir) => node(bin(dir, 'rsbuild'), 'dev', '-c', config(dir, 'rsbuild.config.mjs')),
  parcel: (dir, s) =>
    node(
      bin(dir, 'parcel'),
      'serve',
      s.html,
      '--port',
      String(s.port),
      '--host',
      '127.0.0.1',
      '--dist-dir',
      s.out,
      '--config',
      config(dir, 'parcelrc.json'),
      '--cache-dir',
      s.cache ?? `${s.out}-cache`,
    ),
};

/** The page is loaded again after a change, so what the user did in it is lost. */
export const RELOADS = new Set(['esbuild']);

/** What a bundler got besides the settings that all have. The report lists it. */
export const HELP = {
  esbuild:
    '작은 앱의 워커를 진입점으로 더하고 코드 안의 이름을 바꾸는 플러그인을 넣었다. 페이지(HTML)는 이 도구가 쓴다.',
  rolldown:
    '스타일(Lightning CSS)과 워커 플러그인을 넣고 lazyBarrel을 켰다. 페이지(HTML)는 이 도구가 쓴다.',
  bun: '작은 앱의 워커를 진입점으로 더하고 코드 안의 이름을 바꾸는 플러그인을 넣었다.',
  webpack: 'SWC, CSS, HTML은 문서에 나온 로더와 플러그인으로 처리한다.',
  rollup:
    '스타일, 이미지, 워커, TypeScript, CommonJS를 플러그인으로 처리한다. 기본 힙으로는 메모리가 모자라 12 GB로 늘렸다. 페이지(HTML)는 이 도구가 쓴다.',
  parcel:
    '새로 설치하면 빌드되지 않아 의존성 @lezer/lr을 1.4.5로 고정했다. 이미지 import에 url:을 붙이는 플러그인을 넣고 packageExports를 켰다. 앱 package.json의 main은 라이브러리로 빌드하게 만들어서 지웠다.',
  parcel3: '안정판이 아니라 알파다.',
};

/** What a bundler does not have, which is not the same as getting it wrong. */
export const UNSUPPORTED = {
  zntc: {
    rebuild:
      '빌드를 이어서 하는 API가 없고 watch()만 상태를 유지한다. watch()는 CSS Modules를 쓰는 앱을 받지 않는다.',
  },
  esbuild: { dev: '모듈 교체가 없다. 저장하면 페이지를 다시 읽는다.' },
  rolldown: { dev: '개발 서버가 없다.' },
  bun: {
    dev: '개발 서버가 CSS Modules를 쓰는 앱에서 멈춘다. new Worker(new URL(…))도 묶지 않는다.',
  },
  rollup: { dev: '개발 서버가 없다.' },
  parcel3: { rebuild: '알파에 JS API가 없다.', dev: '알파라 재지 않았다.' },
};
