---
'@zntc/core': patch
---

Hash each resolution key and interned path once before locking its cache shard, then reuse that hash for lookup and insertion.
