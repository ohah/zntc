---
"@zntc/core": patch
---

Give a namespace the names of CommonJS files that a file passes on with `export *`. `export * as ns` of such a file had none of them (also for React Native), `import()` with `--splitting` lost them in ES module and IIFE output, a library built as IIFE or UMD did not return them, and `import * as ns` had a `default` that `export *` does not pass on. With `--preserve-modules --format=cjs` such a file with a default of its own stopped the build ("InvalidPmDefaultBuiltin").
