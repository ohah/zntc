import ReactRefreshPlugin from '@pmmmwh/react-refresh-webpack-plugin';
import CssMinimizerPlugin from 'css-minimizer-webpack-plugin';
import HtmlPlugin from 'html-webpack-plugin';
import MiniCssExtractPlugin from 'mini-css-extract-plugin';
import { mode, settings, TARGET } from './settings.mjs';

const { root, entries, page, library, out, cache, minify, sourcemap, dev, port } = settings;
const transform = { react: { runtime: 'automatic', development: dev, refresh: dev } };
const swc = (parser) => ({
  loader: 'swc-loader',
  options: { jsc: { target: TARGET, parser, transform } },
});
export default {
  mode,
  context: root,
  entry: entries,
  ...(dev ? {} : { devtool: sourcemap && 'source-map' }),
  target: [library ? 'node' : 'web', TARGET],
  cache: cache ? { type: 'filesystem', cacheDirectory: cache } : dev ? { type: 'memory' } : false,
  performance: false,
  stats: 'errors-only',
  experiments: { outputModule: library },
  resolve: { extensions: ['.tsx', '.ts', '.jsx', '.js', '.json'] },
  module: {
    rules: [
      {
        test: /\.css$/,
        use: [
          dev ? 'style-loader' : MiniCssExtractPlugin.loader,
          { loader: 'css-loader', options: { modules: { auto: true, namedExport: false } } },
        ],
      },
      { test: /\.(svg|png)$/, type: 'asset/resource' },
      { test: /\.tsx?$/, exclude: /node_modules/, use: swc({ syntax: 'typescript', tsx: true }) },
      { test: /\.jsx?$/, exclude: /node_modules/, use: swc({ syntax: 'ecmascript', jsx: true }) },
    ],
  },
  optimization: dev
    ? {}
    : {
        minimize: minify,
        minimizer: ['...', new CssMinimizerPlugin()],
      },
  plugins: [
    ...(page ? [new HtmlPlugin({ templateContent: page })] : []),
    ...(dev ? [new ReactRefreshPlugin()] : library ? [] : [new MiniCssExtractPlugin()]),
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
