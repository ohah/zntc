---
'@zntc/core': patch
---

Speed up builds with multiple chunks that use CommonJS interop helpers by locating the helper declarations once per output. Each chunk still checks the declarations and restores its own names.
