---
'@zntc/core': patch
---

Reduce work during output symbol validation by sharing declaration patterns between checks that reach the same AST nodes. Reuse one traversal stack for nested binding patterns.
