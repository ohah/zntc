---
"@zntc/core": patch
---

Keep files that import each other in one chunk when one of them is also opened with `import()`. With `--splitting` their chunks needed each other: the files ran in another order, and with `--format=cjs`, `iife` or `umd` values were `undefined` depending on which chunk was loaded first. Such a file has no chunk of its own any more.
