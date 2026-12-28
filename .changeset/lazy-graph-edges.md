---
'@zntc/core': patch
---

Allocate dependency and importer lists only when the graph records an edge. Modules with few neighbours now use smaller buffers, and an allocation failure leaves both ends of an edge consistent.
