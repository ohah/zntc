---
"@zntc/core": patch
---

`import()` of a file in the same chunk of a split build gives all exports of that file, and their current values. Names that the file exports from other files were missing.
