---
'@zntc/core': patch
---

Avoid copying the syntax tree and allocating an edit journal when runtime conditions and statement lists cannot be simplified. Preserve constant folding and unreachable statement removal.
