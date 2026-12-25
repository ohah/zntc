---
"@zntc/core": patch
---

Read values between files that import each other correctly in the output of `--preserve-modules --format=cjs`. A value that the other file sets after the first import stayed `undefined`, and Node warned about `exports_x` inside a circular dependency.
