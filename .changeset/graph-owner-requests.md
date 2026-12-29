---
'@zntc/core': patch
---

Resolve module paths in parallel and decide which exports to link when the graph owner receives each result. This avoids locking the request table and copying requested names for each re-export.
