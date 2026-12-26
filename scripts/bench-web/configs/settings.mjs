// The same settings for every bundler. bench-web.mjs passes them in the environment:
// { root, entries: { name: file }, html, page, library, worker, out, cache, minify, sourcemap, dev, port }
export const settings = JSON.parse(process.env.BENCH);
export const TARGET = 'es2022';
export const mode = settings.dev ? 'development' : 'production';
export const define = { 'process.env.NODE_ENV': JSON.stringify(mode) };
