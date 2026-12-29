---
'@zntc/core': patch
---

Reuse the verified file size on macOS when reading source for the disk cache. A second version check still prevents caching a file that changed during the read.
