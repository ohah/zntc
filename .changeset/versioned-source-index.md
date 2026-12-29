---
'@zntc/core': patch
---

Reuse the original source from the disk cache on macOS when the file identity, write generation, size and read access still match. Fall back to normal reads on unsupported volumes and whenever validation fails.
