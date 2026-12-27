---
'@zntc/core': patch
---

Speed up linking in large builds by checking independent imports and collecting namespace name collisions in parallel. Build namespace indexes only for modules that use them.
