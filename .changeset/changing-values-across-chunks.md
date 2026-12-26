---
"@zntc/core": patch
---

A changed `export let` is seen in other chunks of a split `cjs`, `iife`, `umd` or `amd` build. They kept the value that it had when they were loaded.
