// Every version that bench-web.mjs compares. Nothing else says which one is used.

/** Per bundler: the packages that it needs. The first one is the bundler itself. */
export const CONTENDERS = {
  zntc: { '@zntc/core': null, '@zntc/web': null }, // from this repository
  esbuild: { esbuild: '0.28.2' },
  rolldown: { rolldown: '1.6.0', lightningcss: '1.33.0' },
  rspack: {
    '@rspack/core': '2.3.7',
    '@rspack/cli': '2.3.7',
    '@rspack/dev-server': '2.2.5',
    '@rspack/plugin-react-refresh': '2.0.4',
    'react-refresh': '0.19.0',
  },
  bun: { bun: '1.5.0' },
  vite: { vite: '8.4.6', '@vitejs/plugin-react': '6.4.0' },
  webpack: {
    webpack: '5.114.4',
    'webpack-cli': '8.0.0',
    'webpack-dev-server': '6.4.1',
    '@pmmmwh/react-refresh-webpack-plugin': '0.6.3',
    '@swc/core': '1.16.32',
    'swc-loader': '0.2.7',
    'css-loader': '7.1.5',
    'style-loader': '4.0.0',
    'css-minimizer-webpack-plugin': '8.0.0',
    'mini-css-extract-plugin': '2.10.2',
    'html-webpack-plugin': '5.6.8',
  },
  rollup: {
    rollup: '5.2.1',
    '@rollup/plugin-commonjs': '29.1.2',
    '@rollup/plugin-json': '6.2.0',
    '@rollup/plugin-node-resolve': '16.1.0',
    '@rollup/plugin-replace': '6.1.0',
    'rollup-plugin-esbuild': '6.2.1',
  },
  rsbuild: { '@rsbuild/core': '2.3.10', '@rsbuild/plugin-react': '2.1.1' },
  // Parcel installs what a browser lacks when it meets a use of it. Here nothing is installed while it builds.
  parcel: { parcel: '2.16.4', buffer: '6.0.3' },
  // Not a stable version, but the newest numbers of the public comparisons are from this one.
  parcel3: { parcel3: 'npm:parcel@3.0.0-alpha.5' },
};

/** What a user of ZNTC gets with it, and the browser that opens the pages. */
export const OTHER_PACKAGES = {
  browserslist: '4.30.0',
  'core-js': '3.52.0',
  'core-js-compat': '3.52.0',
  postcss: '8.5.35',
  'postcss-load-config': '6.0.1',
  'playwright-core': '1.63.0',
  // The applications of this folder.
  react: '19.3.0',
  'react-dom': '19.3.0',
};

/** Without this, parcel 2.16.4 does not build anything since a newer version of it came out. */
export const OVERRIDES = { '@lezer/lr': '1.4.5' };

const ROLLDOWN_BENCHMARKS = {
  url: 'https://github.com/rolldown/benchmarks.git',
  commit: 'c956fe922e0e4fa0226707ecbc33f6e1759edc0c',
};

/**
 * What is built. `source`: a public benchmark, whose files are not changed. `expect`: what the page
 * shows when it works.
 */
export const PROJECTS = {
  small: {
    title: '작은 앱 (CSS, 이미지, JSON, 지연 라우트, 워커)',
    local: 'apps/small',
    entry: 'src/main.tsx',
    worker: 'src/sum.worker.ts',
    pages: [
      {
        ready: `document.querySelector('#worker')?.textContent === '4950'
          && document.images.length === 2 && [...document.images].every((i) => i.naturalWidth > 0)
          && getComputedStyle(document.querySelector('#title')).color === 'rgb(10, 90, 200)'
          && getComputedStyle(document.querySelector('#counter')).borderRadius === '6px'`,
      },
      {
        path: '#/orders',
        ready: `document.querySelector('#orders')?.innerText.includes('$1,299.00')
          && getComputedStyle(document.querySelector('.amount')).color === 'rgb(150, 30, 30)'`,
      },
      { path: '#/people', ready: `document.querySelectorAll('#people li').length === 3` },
      { path: '#/settings', ready: `!!document.querySelector('#settings input')` },
    ],
    edits: {
      component: ['src/components/Counter.tsx', '<button', '<button data-bench="$"'],
      css: ['src/main.css', ':root {', ':root { --bench: $;'],
    },
  },
  library: {
    title: '라이브러리 (진입점 4개)',
    local: 'apps/library',
    library: true,
    // Rsbuild is for applications only. Parcel wants a target in package.json for each entry.
    without: ['rsbuild', 'parcel', 'parcel3'],
    entries: ['src/index.ts', 'src/collections.ts', 'src/text.ts', 'src/async.ts'],
    check: 'check.mjs',
    edits: { component: ['src/shared/invariant.ts', 'RangeError(', 'RangeError("$" && '] },
  },
  'app-1000': {
    title: 'rolldown/benchmarks apps/1000',
    source: ROLLDOWN_BENCHMARKS,
    folder: 'apps/1000',
    entry: 'src/index.jsx',
    pages: [{ ready: `document.querySelectorAll('#root svg').length === 1300` }],
    edits: {
      component: ['src/d0/d0/f0.jsx', '<div className=""', '<div className="" data-bench="$"'],
      css: ['src/index.css', '', ':root { --bench: $; }\n'],
    },
  },
  'app-10000': {
    title: 'rolldown/benchmarks apps/10000',
    source: ROLLDOWN_BENCHMARKS,
    folder: 'apps/10000',
    entry: 'src/index.jsx',
    pages: [{ ready: `document.querySelectorAll('#root svg').length === 9000` }],
    edits: {
      component: ['src/d0/d0/f0.jsx', '<div className=""', '<div className="" data-bench="$"'],
      css: ['src/index.css', '', ':root { --bench: $; }\n'],
    },
  },
  dashboard: {
    title: 'rolldown/benchmarks apps/react-dashboard (라이브러리 37개)',
    source: ROLLDOWN_BENCHMARKS,
    folder: 'apps/react-dashboard',
    entry: 'src/index.tsx',
    install: true,
    prepare: 'generate.mjs',
    pages: [
      {
        ready: `document.querySelector('h1')?.innerText === 'Operating review'
          && getComputedStyle(document.querySelector('aside')).width === '224px'
          && document.images[0]?.naturalWidth > 0`,
      },
      {
        path: 'analytics',
        ready: `document.querySelector('h1')?.innerText === 'Acquisition funnel'`,
      },
      {
        path: 'calendar',
        ready: `document.querySelector('h1')?.innerText === 'Team week planner'
          && [...document.querySelectorAll('section > div')]
            .some((each) => getComputedStyle(each).borderRadius === '12px')`,
      },
      {
        path: 'contacts',
        ready: `document.querySelector('h1')?.innerText === 'Contact directory'
          && [...document.querySelectorAll('section > div')]
            .some((each) => getComputedStyle(each).borderRadius === '10px')`,
      },
    ],
    edits: {
      component: ['src/workspaces/overview.tsx', '<h1>', '<h1 data-bench="$">'],
      css: ['src/styles.css', ':root {', ':root { --bench: $;'],
    },
  },
};
