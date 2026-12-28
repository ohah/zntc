---
'@zntc/core': patch
---

Reduce work during syntax minification by copying editable semantic tables only when a module changes and collecting function bodies only when needed for removal. Reuse parameter scope checks across bindings in the same function.
