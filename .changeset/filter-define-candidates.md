---
'@zntc/core': patch
---

Skip normalization for expressions that cannot match a define key. Modules without matching text also avoid allocating a table of import and export names.
