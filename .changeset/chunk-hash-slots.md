---
'@zntc/core': patch
---

Reduce memory use during tree shaking by grouping imports and re-exports by provider. Split builds now record hash locations as they scan each chunk and update only the files that contain those locations.
