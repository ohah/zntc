---
"@zntc/core": patch
---

Import a CommonJS file that has a chunk of its own, because it is an entry or is opened with `import()`, from another chunk in split `cjs`, `iife`, `umd` and `amd` output. The importing chunk stopped with "require_x is not defined".
