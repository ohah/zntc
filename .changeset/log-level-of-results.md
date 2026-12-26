---
"@zntc/core": patch
---

`logLevel` and `logLimit` only decide what is printed. The results of `build()` and `buildSync()` always hold all errors and warnings. With `logLevel: 'silent'` both lists used to be empty, so a script that wanted a quiet build took a broken one for a good one.
