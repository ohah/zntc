---
'@zntc/core': patch
---

Restore hot-reload runtime names before parallel compilation of large chunks in `zntc dev --lazy`. This prevents workers from modifying the shared name table at the same time.
