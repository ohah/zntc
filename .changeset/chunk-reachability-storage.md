---
'@zntc/core': patch
---

Use one allocation for module reachability during code splitting. Large builds no longer allocate and free a separate bit set per module.
