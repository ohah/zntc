---
'@zntc/core': patch
---

Limit cached directory handles on systems with a file descriptor limit. Large builds can continue reading additional directories by path without exhausting the file descriptors available to the process.
