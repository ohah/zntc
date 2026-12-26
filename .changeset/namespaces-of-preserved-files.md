---
"@zntc/core": patch
---

Export `export * as name from './file'` with `--preserve-modules` when nobody in the build reads `name`. The files that import the namespace of such a file stopped with "does not provide an export named 'name'".
