---
'@zntc/core': patch
---

Reduce memory use when bundling CommonJS dependencies. A wrapper now copies the reference table only when it binds a previously unresolved reference. Earlier snapshots keep their original information.
