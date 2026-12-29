---
'@zntc/core': patch
---

Avoid copying a module’s symbol, reference and scope tables twice during built-in transforms. Edits still use private tables and publish only after validation.
