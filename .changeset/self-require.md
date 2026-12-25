---
"@zntc/core": patch
---

A file that calls `require()` for itself gets its own exports. The bundle stopped with "module.exports is not a function".
