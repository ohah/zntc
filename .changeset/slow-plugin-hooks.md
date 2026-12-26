---
"@zntc/core": patch
---

A plugin hook that takes longer than 30 seconds, or that waits so long for other hooks, is no longer skipped without a word. The build waits for it and prints after 30 seconds which plugin and hook is still running.
