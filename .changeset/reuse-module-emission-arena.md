---
'@zntc/core': patch
---

Reuse up to 256 KiB of temporary space per worker when emitting bundles. Avoid copying source files into temporary source maps that only contribute mappings and names.
