---
"@zntc/core": patch
---

Build circular files with `--preserve-modules --format=cjs` when one of them has an `export * as` that nobody uses. The build ended with `InvalidSynchronousModuleDependency`.
