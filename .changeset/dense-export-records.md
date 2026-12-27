---
'@zntc/core': patch
---

Reduce memory use when linking packages with many exports. The linker now stores one verification record per eligible binding and keeps the lookup index separate.
