---
'@zntc/core': patch
---

Reduce memory use when bundling CommonJS dependencies. A wrapper now updates the references it binds after preparation succeeds, avoiding a second copy of every unresolved reference in the module.
