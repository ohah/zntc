---
"@zntc/core": minor
"@zntc/wasm": minor
---

Without a format, the extension of the output file decides: `-o out.cjs` is written as CommonJS and `-o out.mjs` as an ES module, also with `--out-extension`, `outfile` of `build()` and the new option `outfile` of `transpile()`. `out.cjs` had `import` statements before and could not run. A format that does not fit the extension gives a warning. Transpiling a file with a top-level `await` to CommonJS is an error now instead of a file that Node cannot parse. The native command line uses `format` of `zntc.config.json` for bundles, too.
