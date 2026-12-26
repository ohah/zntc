---
"@zntc/core": patch
"@zntc/wasm": patch
---

Bundle files whose path is put together from constants: `require('./a' + '.js')`, `import('./a' + '.js')` and templates without a value, as esbuild, Rolldown, webpack and Rspack do. The call stayed as it was and failed where the bundle ran. With `minify` it could become an import later on, and a missing file inside of `try` then stopped the build.
