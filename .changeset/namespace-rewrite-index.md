---
'@zntc/core': patch
---

Speed up linking for namespace imports by looking up individual exports in sorted order. Wrapped modules also reuse import binding information when generating initialization code.
