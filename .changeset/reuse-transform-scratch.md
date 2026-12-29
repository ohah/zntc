---
'@zntc/core': patch
---

Reuse temporary transform and validation storage across files on each scan worker, including disk cache hits. Keep installed module data separate and release large temporary blocks.
