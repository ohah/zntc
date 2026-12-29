---
'@zntc/core': patch
---

Reuse directory listings and share one realpath lookup across concurrent imports of sibling files. The resolver stores a second directory name only when the canonical path differs.
