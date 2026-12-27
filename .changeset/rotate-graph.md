---
'@zntc/core': patch
---

Reuse the graph's module storage when applying deterministic module numbers, avoiding a second copy of the entire module list.
