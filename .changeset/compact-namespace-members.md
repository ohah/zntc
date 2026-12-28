---
'@zntc/core': patch
---

Reduce memory and sorting work for namespace imports. Only final exports retain the full import provider information used to validate cross-chunk bindings.
