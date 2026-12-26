---
"@zntc/core": patch
---

With the disk cache, a file with `import type` and `module.exports` keeps its exports in the second build. Files with `import.meta` are now read from the cache as well.
