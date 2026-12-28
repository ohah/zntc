---
'@zntc/core': patch
---

Skip storing duplicate import resolution records for one-shot builds. Persistent module stores still retain replay data and deferred worker diagnostics remain available in all builds.
