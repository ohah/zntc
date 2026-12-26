---
"@zntc/core": patch
---

Report `require()` of a module with top-level `await` as the build error ZNTC0107. The build succeeded, and the values were `undefined` or, in split CJS, IIFE, UMD and AMD output, the program ended without running.
