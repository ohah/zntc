---
'@zntc/core': patch
---

Reduce temporary memory and repeated name lookups during identifier minification by sharing name storage and collecting local reservations one module at a time.
