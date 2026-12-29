---
'@zntc/core': patch
---

Speed up JSON and source map output by scanning strings for escapes in 16-byte blocks on supported CPUs. Also release the temporary buffer if creating an escaped string runs out of memory.
