---
'@zntc/core': patch
---

Speed up builds with many imports and re-exports by indexing only the symbols that can be imported and revisiting evaluation dependencies when new statements or exports become live.
