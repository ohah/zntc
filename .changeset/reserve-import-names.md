---
'@zntc/core': patch
---

Avoid allocating a list per named import while choosing short identifiers. Namespace re-exports reuse a shared traversal buffer.
