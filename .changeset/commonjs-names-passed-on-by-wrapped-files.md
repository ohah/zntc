---
"@zntc/core": patch
---

Fix "require_x is not defined" with `splitting` when an ES module that is loaded with `require()` exports names of a CommonJS file in another chunk: `export * as old from './old.cjs'`.
