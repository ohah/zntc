---
"@zntc/core": patch
---

An `iife` in one file waits for a module with top-level `await` that is imported and also opened with `import()`. What the import read was `undefined`.
