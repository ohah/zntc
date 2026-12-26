---
"@zntc/core": patch
---

Threads that resolve imports at the same time no longer write to the same memory without a lock.
