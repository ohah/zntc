---
'@zntc/core': patch
---

Avoid allocating an export name table for modules with fewer than eight local exports and no re-exports.
