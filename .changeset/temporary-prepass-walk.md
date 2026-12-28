---
'@zntc/core': patch
---

Reduce memory retained during bundling by releasing temporary AST traversal data as soon as each module finishes its transform prepass.
