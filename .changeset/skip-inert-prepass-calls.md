---
'@zntc/core': patch
---

Avoid copying the syntax tree and creating an edit journal when a module only contains arithmetic, comparisons or method calls that the minifier leaves unchanged.
