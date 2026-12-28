---
'@zntc/core': patch
---

Reuse a single directory listing when several imports first resolve files in the same folder concurrently. This also avoids duplicate lookups of missing folders.
