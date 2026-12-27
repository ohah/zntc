---
'@zntc/core': patch
---

Stop searching for the CommonJS runtime once the linker has found both the runtime symbol and an included wrapper. This reduces repeated work when emitting multiple chunks.
