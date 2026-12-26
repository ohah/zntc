---
"@zntc/core": patch
---

Fix two errors of `splitting` with `format: 'cjs'` when files are loaded both with `require()` and with `import()`: "__toESM is not defined" and "__export$1 is not a function" next to an `import()` of a CommonJS file, and "require_x is not defined" for a name of a CommonJS file in another chunk.
