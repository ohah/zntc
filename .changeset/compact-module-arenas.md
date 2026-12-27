---
'@zntc/core': patch
---

Reduce memory use when bundling many modules by reserving space for each file’s parsed arrays together. If the reservation fails, the module can still keep the parsed result.
