---
'@zntc/core': patch
---

Let bundler workers read immutable module and source indexes without contending on the same lock. Keep repairs and additions separate until the cache is saved.
