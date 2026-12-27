---
"@zntc/core": patch
---

Reduce disk cache reads and writes by grouping small module snapshots. Large modules still use individual cache files.
