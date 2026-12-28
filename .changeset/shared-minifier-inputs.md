---
'@zntc/core': patch
---

Reduce repeated syntax tree scans during minification. Inlining and dead declaration removal now share the same declaration index, and the minifier allocates editable reference records only for reads it changes.
