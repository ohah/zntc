---
'@zntc/core': patch
---

Reduce build time and memory use for large packages by reusing statement analysis, rescanning imports only when more statements become reachable, and releasing temporary indexes before emitting bundles.
