---
'@zntc/core': patch
---

Reduce temporary memory during minification and symbol checks. AST walks read top-level statements in place, and declaration conversion keeps only a bit per node for reachability.
