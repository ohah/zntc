---
'@zntc/core': patch
---

Reduce repeated work when minifying JavaScript by sharing one reference index across dead store checks. Split bundles skip unused export name lists for semantic ESM modules and distribute module printing by AST size while preserving output order. Both emitters now process pending CommonJS initializers once in execution order.
