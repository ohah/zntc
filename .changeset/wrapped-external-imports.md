---
"@zntc/core": patch
---

An ES module that `import()` or `require()` loads into the same file can import external packages and Node modules. In ES module output its imports were gone, so `await import('axios')` failed with "url is not defined". In CommonJS output its functions could not read them. Exports like `export { x } from 'pkg'`, `export * from 'pkg'` and `import { x } from 'pkg'; export { x }` were missing.
