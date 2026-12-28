---
'@zntc/core': patch
---

Reduce memory used by source maps by storing each mapping in 24 bytes instead of 28. Named mappings still retain the original identifier after minification.
