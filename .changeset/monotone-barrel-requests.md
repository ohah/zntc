---
'@zntc/core': patch
---

Keep the dependencies of side-effect-free re-exports stable across parallel builds when a module exposes a namespace that only another importer reads by name.
