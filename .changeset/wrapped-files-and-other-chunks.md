---
"@zntc/core": patch
---

Fix "require_x is not defined" with `splitting` when an ES module that is loaded with `require()` or `import()` imports a CommonJS file of another chunk.
