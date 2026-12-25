---
"@zntc/core": patch
---

With splitting and CommonJS, IIFE, UMD or AMD output, `import()` of a file that only has a default export gives a namespace with `default`, and files that share such an export read it correctly. `import()` of a CommonJS file no longer fails with `__toESM is not defined`.
