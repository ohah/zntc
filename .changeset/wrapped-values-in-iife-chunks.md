---
"@zntc/core": patch
---

Read the exports of a file that `import` and `require()` both use correctly with `--splitting` and `--format=iife` (also `umd` and `amd`). They were `undefined` in other chunks (`time is not a function`).
