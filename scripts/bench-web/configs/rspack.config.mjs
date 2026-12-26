import { rspack } from '@rspack/core';
import { ReactRefreshRspackPlugin } from '@rspack/plugin-react-refresh';
import { mode, settings, TARGET } from './settings.mjs';

const { root, entries, page, library, out, cache, minify, sourcemap, dev, port } = settings;
const swc = {
  detectSyntax: 'auto',
  jsc: {
    target: TARGET,
    transform: { react: { runtime: 'automatic', development: dev, refresh: dev } },
  },
};
export default {
  mode,
  context: root,
  entry: entries,
  ...(dev ? {} : { devtool: sourcemap && 'source-map' }),
  target: [library ? 'node' : 'web', TARGET],
  cache: cache ? { type: 'persistent', storage: { type: 'filesystem', directory: cache } } : dev,
  performance: false,
  stats: 'errors-only',
  resolve: { extensions: ['.tsx', '.ts', '.jsx', '.js', '.json'] },
  module: {
    // `import styles from './x.module.css'`
    parser: { 'css/auto': { namedExports: false } },
    rules: [
      { test: /\.css$/, type: 'css/auto' },
      { test: /\.(svg|png)$/, type: 'asset/resource' },
      {
        test: /\.[jt]sx?$/,
        exclude: /node_modules/,
        use: { loader: 'builtin:swc-loader', options: swc },
      },
    ],
  },
  optimization: dev ? {} : { minimize: minify },
  plugins: [
    ...(page ? [new rspack.HtmlRspackPlugin({ templateContent: page })] : []),
    ...(dev ? [new ReactRefreshRspackPlugin()] : []),
  ],
  output: {
    path: out,
    filename: '[name].js',
    ...(library && { module: true, chunkFormat: 'module', library: { type: 'module' } }),
  },
  ...(dev && {
    devServer: { host: '127.0.0.1', allowedHosts: ['localhost'], port, hot: true, open: false },
  }),
};
